import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../data/api/local_skill_fetcher.dart';
import '../../../data/models/skill_models.dart';
import '../../../data/prefs/active_connection.dart';
import '../../../data/repo/mcp_repository.dart';
import '../../../data/repo/skill_repository.dart';
import '../../../domain/formatters.dart';
import '../../../theme/qingya_motion.dart';
import '../../../theme/qingya_theme.dart';
import '../common/dashboard_card.dart';
import '../common/desktop_only_hint_card.dart';
import '../common/glass_surface.dart';
import '../common/local_path_picker.dart';
import '../common/qingya_form_widgets.dart';
import '../common/qingya_markdown_view.dart';
import '../empty_state.dart';
import '../mcp/mcp_common_widgets.dart';
import 'skill_common_widgets.dart';

/// 弹出统一的「添加技能」弹窗：
/// 支持粘贴 GitHub 仓库、owner/repo@skill、`npx skills add` 命令，或选择本机归档包 / 技能目录并进入安全预检。
Future<bool?> showAddSkillSheet(
  BuildContext context, {
  required List<SkillMachineStatus> machines,
  SkillMachineStatus? selectedMachine,
}) {
  return showQingyaAdaptiveSheet<bool>(
    context: context,
    desktopMaxWidth: 580,
    builder: (_) => _AddSkillSheet(
      machines: machines,
      selectedMachine: selectedMachine,
    ),
  );
}

/// 弹出新增/编辑自定义私有 Git 技能源弹窗（供「设置 › 技能管理」调用）。
Future<bool?> showSkillSourceEditorSheet(
  BuildContext context, {
  SkillSource? existing,
  required List<SkillMachineStatus> machines,
}) {
  return showQingyaAdaptiveSheet<bool>(
    context: context,
    desktopMaxWidth: 520,
    builder: (_) => _SkillSourceEditorSheet(
      existing: existing,
      machines: machines,
    ),
  );
}

Future<String?> _showSkillSubpathPickerSheet(
  BuildContext context,
  List<String> paths,
) {
  return showQingyaAdaptiveSheet<String>(
    context: context,
    desktopMaxWidth: 480,
    builder: (ctx) {
      final c = ctx.qingya;
      return QingyaModalScaffold(
        title: '选择仓库中的目标技能目录',
        subtitle: '检测到该仓库包含 ${paths.length} 个候选技能目录，请选择要预览与安装的子路径',
        cancelLabel: '取消',
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (var i = 0; i < paths.length; i++) ...[
              if (i > 0) Divider(height: 1, color: c.divider),
              InkWell(
                borderRadius: BorderRadius.circular(QingyaRadius.sm),
                onTap: () => Navigator.of(ctx).pop(paths[i]),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 11,
                  ),
                  child: Row(
                    children: [
                      Icon(Icons.folder_outlined, size: 16, color: c.primary),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          paths[i],
                          style: qingyaMonoStyle(
                            size: 12.5,
                            color: c.textPrimary,
                            tabular: false,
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
              ),
            ],
          ],
        ),
      );
    },
  );
}

/// 执行技能远端/本机预检并在通过后打开安全审查安装弹窗。
/// `onFetchingChanged` 可供上层弹窗在网络拉取完成、弹出二级确认框前及时停止加载动画。
Future<bool> previewAndReviewSkillInstall(
  BuildContext context,
  WidgetRef ref, {
  required String input,
  String sourceId = '',
  String subpath = '',
  String fetcherMachineId = '',
  bool preferLocalFetch = true,
  String marketName = '',
  String marketSlug = '',
  required List<SkillMachineStatus> machines,
  SkillMachineStatus? selectedMachine,
  ValueChanged<bool>? onFetchingChanged,
}) async {
  final trimmed = input.trim();
  if (trimmed.isEmpty) return false;
  final repo = ref.read(skillRepositoryProvider.notifier);
  final rootNav = Navigator.maybeOf(context, rootNavigator: true);
  final lower = trimmed.toLowerCase();

  onFetchingChanged?.call(true);
  SkillFetchPreviewResponse? preview;
  try {
    final isLocalArchive = !lower.startsWith('http://') &&
        !lower.startsWith('https://') &&
        (lower.endsWith('.zip') ||
            lower.endsWith('.tar.gz') ||
            lower.endsWith('.tgz'));
    if (isLocalArchive) {
      preview = await repo.uploadArchivePreviewFromPath(trimmed);
    } else {
      final effectiveFetcher = fetcherMachineId.isNotEmpty
          ? fetcherMachineId
          : ((trimmed.startsWith('/') ||
                  trimmed.startsWith('~/') ||
                  RegExp(r'^[A-Za-z]:[\\/]').hasMatch(trimmed))
              ? (selectedMachine?.machineId ?? '')
              : '');
      preview = await repo.previewFetch(
        SkillFetchRequest(
          sourceInput: trimmed,
          sourceId: sourceId,
          subpath: subpath,
          fetcherMachineId: effectiveFetcher,
          preferLocalFetch: preferLocalFetch,
          marketName: marketName,
          marketSlug: marketSlug,
        ),
      );
    }
  } finally {
    onFetchingChanged?.call(false);
  }
  final dialogContext = context.mounted
      ? context
      : (rootNav != null && rootNav.mounted ? rootNav.context : null);
  if (dialogContext == null || preview == null) return false;
  if (preview.availablePaths.isNotEmpty && preview.bundle.sha256.isEmpty) {
    final pickedPath =
        await _showSkillSubpathPickerSheet(dialogContext, preview.availablePaths);
    if (!dialogContext.mounted ||
        pickedPath == null ||
        pickedPath.trim().isEmpty) {
      return false;
    }
    return previewAndReviewSkillInstall(
      dialogContext,
      ref,
      input: trimmed,
      sourceId: sourceId,
      subpath: pickedPath.trim(),
      fetcherMachineId: fetcherMachineId,
      preferLocalFetch: preferLocalFetch,
      marketName: marketName,
      marketSlug: marketSlug,
      machines: machines,
      selectedMachine: selectedMachine,
      onFetchingChanged: onFetchingChanged,
    );
  }

  final installed = await showSkillInstallReviewDialog(
    dialogContext,
    preview: preview,
    machines: machines,
    selectedMachine: selectedMachine,
  );
  if (dialogContext.mounted && installed == true) {
    ScaffoldMessenger.maybeOf(dialogContext)
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text('已安装技能「${preview.name}」')));
    return true;
  }
  return false;
}

class _AddSkillSheet extends ConsumerStatefulWidget {
  const _AddSkillSheet({
    required this.machines,
    this.selectedMachine,
  });

  final List<SkillMachineStatus> machines;
  final SkillMachineStatus? selectedMachine;

  @override
  ConsumerState<_AddSkillSheet> createState() => _AddSkillSheetState();
}

class _AddSkillSheetState extends ConsumerState<_AddSkillSheet> {
  static const _kFetchNodeServerDirect = '__server_direct__';

  final _inputCtrl = TextEditingController();
  String _fetcherMachineId = '';
  bool _advancedExpanded = false;
  bool _submitting = false;
  String? _error;

  @override
  void dispose() {
    _inputCtrl.dispose();
    super.dispose();
  }

  Future<void> _pasteClipboard() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final txt = data?.text?.trim() ?? '';
    if (!mounted || txt.isEmpty) return;
    setState(() {
      _inputCtrl.text = txt;
      _error = null;
    });
  }

  Future<void> _pickFolder() async {
    final picked = await pickLocalDirectory(dialogTitle: '选择本地技能目录');
    if (!mounted || picked == null || picked.isEmpty) return;
    setState(() {
      _inputCtrl.text = picked;
      _error = null;
    });
  }

  Future<void> _pickArchive() async {
    final picked = await pickLocalSkillArchiveFile(dialogTitle: '选择技能归档包');
    if (!mounted || picked == null || picked.isEmpty) return;
    setState(() {
      _inputCtrl.text = picked;
      _error = null;
    });
  }

  Future<void> _submit({String? overrideInput, String sourceId = ''}) async {
    final raw = (overrideInput ?? _inputCtrl.text).trim();
    if (raw.isEmpty) {
      setState(() => _error = '请输入仓库地址、安装命令，或选择本地技能目录与归档包');
      return;
    }
    setState(() => _error = null);
    final forceServer = _fetcherMachineId == _kFetchNodeServerDirect;
    final effectiveFetcherMachineId = forceServer ? '' : _fetcherMachineId;
    final ok = await previewAndReviewSkillInstall(
      context,
      ref,
      input: raw,
      sourceId: sourceId,
      fetcherMachineId: effectiveFetcherMachineId,
      preferLocalFetch: !forceServer,
      machines: widget.machines,
      selectedMachine: widget.selectedMachine,
      onFetchingChanged: (loading) {
        if (mounted) setState(() => _submitting = loading);
      },
    );
    if (!mounted) return;
    if (ok) {
      Navigator.of(context).pop(true);
    } else {
      final repoErr = ref.read(skillRepositoryProvider).error;
      if (repoErr != null && repoErr.isNotEmpty) {
        setState(() => _error = repoErr);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final conn = ref.watch(activeConnectionProvider);
    final skillState = ref.watch(skillRepositoryProvider);
    final canPickLocal = canBrowseLocalMachinePaths(
      connection: conn,
      machineId: widget.selectedMachine?.machineId,
    );
    final onlineMachines = widget.machines.where((m) => m.online).toList();
    final sources = skillState.sources;

    return QingyaModalScaffold(
      title: '添加技能',
      subtitle: '支持粘贴仓库地址 / npx skills add 命令，或导入本机归档包与技能目录',
      errorText: _error,
      confirmLabel: '解析并预检',
      confirmIcon: Icons.verified_user_outlined,
      confirmLoading: _submitting,
      onConfirm: _submitting ? null : () => unawaited(_submit()),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Text(
                    '技能来源地址、安装命令或本地路径',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w500,
                      color: c.textSecondary,
                    ),
                  ),
                  const Spacer(),
                  QingyaInlineGhostPill(
                    label: '粘贴剪贴板',
                    icon: Icons.content_paste_go_rounded,
                    onTap: () => unawaited(_pasteClipboard()),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              TextField(
                key: const ValueKey('skill_paste_input'),
                controller: _inputCtrl,
                autofocus: true,
                onChanged: (_) {
                  if (_error != null) setState(() => _error = null);
                },
                onSubmitted: (_) => unawaited(_submit()),
                style: qingyaMonoStyle(
                  size: 12.5,
                  color: c.textPrimary,
                  tabular: false,
                ),
                decoration: InputDecoration(
                  isDense: true,
                  filled: true,
                  fillColor: c.isDark
                      ? c.scaffold
                      : c.scaffold.withValues(alpha: 0.72),
                  hintText:
                      'anthropics/skills@frontend-craft、npx skills add ... 或本地路径',
                  hintStyle: TextStyle(
                    fontSize: 12,
                    color: c.textTertiary.withValues(alpha: 0.75),
                  ),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 11,
                    vertical: 10,
                  ),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(QingyaRadius.sm),
                    borderSide: BorderSide(
                      color: c.hairline.withValues(alpha: 0.9),
                      width: 0.85,
                    ),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(QingyaRadius.sm),
                    borderSide: BorderSide(
                      color: c.primary.withValues(alpha: 0.78),
                      width: 1.25,
                    ),
                  ),
                ),
              ),
            ],
          ),
          if (canPickLocal) ...[
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                QingyaInlineGhostPill(
                  label: '选择本地技能目录…',
                  icon: Icons.folder_open_rounded,
                  onTap: _submitting ? null : () => unawaited(_pickFolder()),
                ),
                QingyaInlineGhostPill(
                  label: '选择压缩归档 (.zip / .tar.gz)…',
                  icon: Icons.folder_zip_outlined,
                  onTap: _submitting ? null : () => unawaited(_pickArchive()),
                ),
              ],
            ),
          ],
          if (sources.isNotEmpty) ...[
            const SizedBox(height: 14),
            Text(
              '已配置的私有 Git 源',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w500,
                color: c.textSecondary,
              ),
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final src in sources)
                  QingyaInlineGhostPill(
                    label: '从 ${src.name} 拉取',
                    icon: Icons.source_outlined,
                    onTap: _submitting
                        ? null
                        : () {
                            _fetcherMachineId = src.fetcherMachineId;
                            unawaited(
                              _submit(
                                overrideInput: src.repoUrl,
                                sourceId: src.id,
                              ),
                            );
                          },
                  ),
              ],
            ),
          ],
          if (supportsLocalSkillFetch || onlineMachines.isNotEmpty) ...[
            const SizedBox(height: 12),
            QingyaFormAdvancedSection(
              title: '高级拉取选项',
              summary: _fetcherMachineId == _kFetchNodeServerDirect
                  ? '仅服务端直连拉取'
                  : (_fetcherMachineId.isEmpty
                      ? (supportsLocalSkillFetch
                          ? '本机代理拉取后上传'
                          : '服务端直连拉取')
                      : '经指定设备中转拉取'),
              expanded: _advancedExpanded,
              onToggle: () =>
                  setState(() => _advancedExpanded = !_advancedExpanded),
              child: QingyaOptionPills<String>(
                label: '仓库下载节点',
                value: _fetcherMachineId,
                options: [
                  if (supportsLocalSkillFetch) ...[
                    const ('', '本机拉取后上传（推荐）'),
                    const (_kFetchNodeServerDirect, '仅服务端直连'),
                  ] else
                    const ('', '服务端直连（公网优先）'),
                  for (final m in onlineMachines)
                    (m.machineId, '经 ${m.displayName} 中转'),
                ],
                onChanged: (v) => setState(() => _fetcherMachineId = v),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// Tab 2（技能市场）：专注公开市场检索与浏览，粘贴安装与本地归档统一收敛至「添加技能」弹窗，私有源归入「设置 › 技能管理」。
class SkillsDiscoverTab extends ConsumerStatefulWidget {
  const SkillsDiscoverTab({
    super.key,
    required this.state,
    required this.machines,
    required this.selectedMachine,
  });

  final SkillState state;
  final List<SkillMachineStatus> machines;
  final SkillMachineStatus? selectedMachine;

  @override
  ConsumerState<SkillsDiscoverTab> createState() => _SkillsDiscoverTabState();
}

class _SkillsDiscoverTabState extends ConsumerState<SkillsDiscoverTab> {
  static const _quickTopics = <(String, String)>[
    ('code review', '代码审查'),
    ('frontend', '前端设计'),
    ('git', 'Git 协作'),
    ('testing', '自动化测试'),
    ('react', 'React'),
    ('docker', 'Docker'),
    ('security', '安全审计'),
    ('docs', '技术文档'),
  ];

  final _marketSearchCtrl = TextEditingController();
  String _marketSource = 'all';

  @override
  void dispose() {
    _marketSearchCtrl.dispose();
    super.dispose();
  }

  void _triggerSearch(SkillRepository repo, {String? overrideQuery}) {
    final q = (overrideQuery ?? _marketSearchCtrl.text).trim();
    if (overrideQuery != null) {
      _marketSearchCtrl.text = q;
      _marketSearchCtrl.selection = TextSelection.collapsed(offset: q.length);
    }
    setState(() {});
    unawaited(repo.searchMarkets(query: q, source: _marketSource));
  }

  Future<void> _openMarketSkillDetail(
    BuildContext context,
    SkillSearchResult item, {
    required bool installed,
  }) async {
    final triggerInstall = await showMcpDetailPanel<bool>(
      context,
      title: item.name,
      drawerWidth: 540,
      child: _MarketSkillDetailPanel(
        item: item,
        installed: installed,
      ),
    );
    if (triggerInstall == true && context.mounted) {
      await previewAndReviewSkillInstall(
        context,
        ref,
        input: item.installSpec,
        subpath: item.subpath,
        marketName: item.market,
        marketSlug: item.slug,
        machines: widget.machines,
        selectedMachine: widget.selectedMachine,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final desktopEdit = isSkillDesktopEditMode(context);

    if (!desktopEdit) {
      return const Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          QingyaDesktopOnlyHintCard(
            title: '搜索与安装技能请在桌面端操作',
            message: '为确保安装前完成完整的文件审查与风险确认，技能市场安装与本地导入请在桌面端进行。',
          ),
        ],
      );
    }

    final repo = ref.read(skillRepositoryProvider.notifier);
    final settings = widget.state.settings;
    final marketResp = widget.state.discoverResponse;

    if (!settings.enablePublicMarkets) {
      return DashboardCard(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
        child: EmptyState(
          compact: true,
          icon: Icons.cloud_off_rounded,
          title: '在线技能市场已关闭',
          subtitle:
              '当前处于离线或隐私模式，可在「设置 › 技能管理」中开启市场检索，或直接通过「添加技能」导入地址与本地包。',
          action: Wrap(
            spacing: 8,
            children: [
              McpSoftActionButton(
                label: '添加技能',
                icon: Icons.add_rounded,
                primary: true,
                compact: true,
                onTap: () => unawaited(
                  showAddSkillSheet(
                    context,
                    machines: widget.machines,
                    selectedMachine: widget.selectedMachine,
                  ),
                ),
              ),
              McpSoftActionButton(
                label: '市场设置',
                compact: true,
                onTap: () => navigateToSkillSettings(context),
              ),
            ],
          ),
        ),
      );
    }

    final installedSlugs = <String>{
      for (final s in widget.state.skills) s.slug.trim().toLowerCase(),
    };

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildSearchToolbar(context, c, repo),
        if (marketResp != null && !widget.state.discoverLoading) ...[
          const SizedBox(height: 10),
          _buildResultSummaryBar(c, marketResp),
        ],
        const SizedBox(height: 14),
        QingyaFadeThroughSwitcher(
          child: widget.state.discoverLoading && marketResp == null
              ? KeyedSubtree(
                  key: const ValueKey('discover-loading'),
                  child: DashboardCard(
                    padding: const EdgeInsets.symmetric(vertical: 42),
                    child: Center(
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          SizedBox(
                            width: 15,
                            height: 15,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: c.primary,
                            ),
                          ),
                          const SizedBox(width: 10),
                          Text(
                            '正在检索公开技能并补齐说明…',
                            style: TextStyle(
                              fontSize: 13,
                              color: c.textSecondary,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                )
              : marketResp == null
                  ? KeyedSubtree(
                      key: const ValueKey('discover-browse'),
                      child: _buildBrowseEmptyState(c, repo),
                    )
                  : marketResp.items.isEmpty
                      ? KeyedSubtree(
                          key: ValueKey(
                            'discover-empty-${marketResp.query}-$_marketSource',
                          ),
                          child: DashboardCard(
                            padding: const EdgeInsets.symmetric(
                              vertical: 34,
                              horizontal: 20,
                            ),
                            child: EmptyState(
                              compact: true,
                              icon: Icons.search_off_rounded,
                              title: '未找到匹配的公开技能',
                              subtitle: '可以换个英文关键词，或切换数据源后再试。',
                              action: Wrap(
                                spacing: 8,
                                runSpacing: 8,
                                alignment: WrapAlignment.center,
                                children: [
                                  for (final topic in _quickTopics.take(4))
                                    FilterPill(
                                      label: topic.$2,
                                      selected: false,
                                      onTap: () => _triggerSearch(
                                        repo,
                                        overrideQuery: topic.$1,
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ),
                        )
                      : KeyedSubtree(
                          key: ValueKey(
                            'discover-grid-${marketResp.query}-$_marketSource',
                          ),
                          child: _buildMarketGrid(
                            context,
                            c,
                            marketResp.items,
                            installedSlugs,
                          ),
                        ),
        ),
      ],
    );
  }

  Widget _buildSearchToolbar(
    BuildContext context,
    QingyaPalette c,
    SkillRepository repo,
  ) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final wideBar = constraints.maxWidth >= 900;
        final searchBox = SizedBox(
          height: 38,
          child: TextField(
            controller: _marketSearchCtrl,
            onChanged: (_) => setState(() {}),
            onSubmitted: (q) => _triggerSearch(repo, overrideQuery: q),
            style: TextStyle(fontSize: 13, color: c.textPrimary),
            decoration: InputDecoration(
              hintText: '搜索 skills.sh / ClawHub 公开技能…',
              hintStyle: TextStyle(fontSize: 13, color: c.textTertiary),
              filled: true,
              fillColor: c.card,
              prefixIcon: Icon(
                Icons.search_rounded,
                size: 17,
                color: c.textTertiary,
              ),
              suffixIcon: _marketSearchCtrl.text.isEmpty
                  ? null
                  : IconButton(
                      onPressed: () {
                        _marketSearchCtrl.clear();
                        setState(() {});
                      },
                      icon: Icon(
                        Icons.close_rounded,
                        size: 15,
                        color: c.textTertiary,
                      ),
                    ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(QingyaRadius.md),
                borderSide: BorderSide(color: c.hairline),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(QingyaRadius.md),
                borderSide: BorderSide(
                  color: c.primary.withValues(alpha: 0.72),
                  width: 1.2,
                ),
              ),
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 12,
                vertical: 8,
              ),
            ),
          ),
        );

        final sourceToggle = SegmentedToggle<String>(
          compact: true,
          value: _marketSource,
          options: const [
            ('all', '全部'),
            (kSkillMarketSkillsSh, 'skills.sh'),
            (kSkillMarketClawHub, 'ClawHub'),
          ],
          onChanged: (src) {
            if (src == _marketSource) return;
            setState(() => _marketSource = src);
            if (_marketSearchCtrl.text.trim().isNotEmpty ||
                widget.state.discoverResponse != null) {
              _triggerSearch(repo);
            }
          },
        );

        final searchBtn = McpSoftActionButton(
          label: '搜索',
          icon: Icons.search_rounded,
          primary: true,
          loading: widget.state.discoverLoading,
          onTap: () => _triggerSearch(repo),
        );

        final manualImportBtn = McpSoftActionButton(
          label: '手动导入',
          icon: Icons.add_link_rounded,
          onTap: () => unawaited(
            showAddSkillSheet(
              context,
              machines: widget.machines,
              selectedMachine: widget.selectedMachine,
            ),
          ),
        );

        if (wideBar) {
          return Row(
            children: [
              SizedBox(width: 340, child: searchBox),
              const SizedBox(width: 10),
              sourceToggle,
              const SizedBox(width: 10),
              searchBtn,
              const Spacer(),
              manualImportBtn,
            ],
          );
        }

        return Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            ConstrainedBox(
              constraints: const BoxConstraints(minWidth: 240, maxWidth: 420),
              child: searchBox,
            ),
            sourceToggle,
            searchBtn,
            manualImportBtn,
          ],
        );
      },
    );
  }

  Widget _buildResultSummaryBar(
    QingyaPalette c,
    SkillSearchResponse marketResp,
  ) {
    final queryText = marketResp.query.trim();
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 2),
      child: Row(
        children: [
          QingyaBreathingDot(
            color: marketResp.items.isNotEmpty ? c.done : c.textTertiary,
            size: 6.5,
            breathing: false,
          ),
          const SizedBox(width: 7),
          Expanded(
            child: Text(
              '${queryText.isEmpty ? '共 ${marketResp.items.length} 个公开技能 · 按热度排序' : '「$queryText」共 ${marketResp.items.length} 个结果 · 点击卡片可查看完整说明'}${marketResp.fetchedLocally ? ' · 本机检索' : ''}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                color: c.textTertiary,
                fontFeatures: kTabularFigures,
              ),
            ),
          ),
          if (marketResp.warnings.isNotEmpty) ...[
            const SizedBox(width: 10),
            Tooltip(
              message: marketResp.warnings.join('\n'),
              child: McpTagPill(
                label: '部分数据源受限',
                color: c.working,
                background: c.workingSoft,
                icon: Icons.info_outline_rounded,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildBrowseEmptyState(QingyaPalette c, SkillRepository repo) {
    return DashboardCard(
      padding: const EdgeInsets.symmetric(vertical: 34, horizontal: 24),
      child: Column(
        children: [
          EmptyState(
            compact: true,
            icon: Icons.travel_explore_rounded,
            title: '搜索公开技能市场',
            subtitle:
                '支持同时检索 skills.sh 与 ClawHub，安装前均会自动读取 SKILL.md 并完成静态安全检查。',
          ),
          const SizedBox(height: 14),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            alignment: WrapAlignment.center,
            children: [
              for (final topic in _quickTopics)
                FilterPill(
                  label: topic.$2,
                  selected: false,
                  onTap: () => _triggerSearch(repo, overrideQuery: topic.$1),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildMarketGrid(
    BuildContext context,
    QingyaPalette c,
    List<SkillSearchResult> items,
    Set<String> installedSlugs,
  ) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final cols = constraints.maxWidth >= 1520
            ? 3
            : (constraints.maxWidth >= 860 ? 2 : 1);

        Widget buildCard(
          SkillSearchResult item,
          int index, {
          required bool expandHeight,
        }) {
          final installed =
              installedSlugs.contains(item.slug.trim().toLowerCase());
          return QingyaEntrance(
            key: ValueKey('market-skill-${item.market}-${item.slug}'),
            index: index,
            child: _MarketSkillCard(
              item: item,
              installed: installed,
              expandHeight: expandHeight,
              onTap: () => unawaited(
                _openMarketSkillDetail(
                  context,
                  item,
                  installed: installed,
                ),
              ),
              onPreviewInstall: () => unawaited(
                previewAndReviewSkillInstall(
                  context,
                  ref,
                  input: item.installSpec,
                  subpath: item.subpath,
                  marketName: item.market,
                  marketSlug: item.slug,
                  machines: widget.machines,
                  selectedMachine: widget.selectedMachine,
                ),
              ),
            ),
          );
        }

        if (cols == 1) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var i = 0; i < items.length; i++) ...[
                if (i > 0) const SizedBox(height: 10),
                RepaintBoundary(
                  child: buildCard(items[i], i, expandHeight: false),
                ),
              ],
            ],
          );
        }

        final rowCount = (items.length + cols - 1) ~/ cols;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (var r = 0; r < rowCount; r++) ...[
              if (r > 0) const SizedBox(height: 12),
              RepaintBoundary(
                child: IntrinsicHeight(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (var col = 0; col < cols; col++) ...[
                        if (col > 0) const SizedBox(width: 12),
                        Expanded(
                          child: r * cols + col < items.length
                              ? buildCard(
                                  items[r * cols + col],
                                  r * cols + col,
                                  expandHeight: true,
                                )
                              : const SizedBox.shrink(),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ],
          ],
        );
      },
    );
  }
}

/// 技能市场统一三段式卡片：头部标识与动作 / 固定两行简介 / 底部来源与热度指标。
class _MarketSkillCard extends StatefulWidget {
  const _MarketSkillCard({
    required this.item,
    required this.installed,
    required this.expandHeight,
    required this.onTap,
    required this.onPreviewInstall,
  });

  final SkillSearchResult item;
  final bool installed;
  final bool expandHeight;
  final VoidCallback onTap;
  final VoidCallback onPreviewInstall;

  @override
  State<_MarketSkillCard> createState() => _MarketSkillCardState();
}

class _MarketSkillCardState extends State<_MarketSkillCard> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final item = widget.item;
    final provenance = item.repo.trim().isNotEmpty
        ? item.repo.trim()
        : (item.author.trim().isNotEmpty
            ? '@${item.author.trim()}'
            : item.market);
    final hasDesc = item.description.trim().isNotEmpty;
    final fallbackDesc = item.repo.trim().isNotEmpty
        ? '来自 ${item.repo.trim()} 的公开技能，点击查看详情与安装前预览'
        : '点击查看详情并执行安装前安全预检';

    return QingyaTapScale(
      onTap: widget.onTap,
      pressedScale: 0.992,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: AnimatedContainer(
          duration: QingyaMotion.duration(context, QingyaMotion.fast),
          curve: QingyaMotion.enterCurve,
          decoration: BoxDecoration(
            color: _hovered ? c.cardElevated : c.card,
            borderRadius: BorderRadius.circular(QingyaRadius.md),
            border: Border.all(
              color: _hovered
                  ? c.cardHoverBorder
                  : (widget.installed
                      ? c.done.withValues(alpha: c.isDark ? 0.32 : 0.24)
                      : c.hairline),
            ),
            boxShadow: _hovered ? c.cardHoverShadow : c.cardShadow,
          ),
          clipBehavior: Clip.antiAlias,
          child: Material(
            color: Colors.transparent,
            borderRadius: BorderRadius.circular(QingyaRadius.md),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: widget.onTap,
              hoverColor: Colors.transparent,
              child: Column(
                mainAxisSize:
                    widget.expandHeight ? MainAxisSize.max : MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (widget.installed)
                    SizedBox(
                      height: 2,
                      child: ColoredBox(color: c.done.withValues(alpha: 0.78)),
                    ),
                  () {
                    final inner = Padding(
                      padding: const EdgeInsets.fromLTRB(16, 14, 16, 13),
                      child: Column(
                        mainAxisSize: widget.expandHeight
                            ? MainAxisSize.max
                            : MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Container(
                                width: 34,
                                height: 34,
                                decoration: BoxDecoration(
                                  color: widget.installed
                                      ? c.doneSoft.withValues(
                                          alpha: c.isDark ? 0.45 : 0.72,
                                        )
                                      : c.surfaceSubtle,
                                  borderRadius:
                                      BorderRadius.circular(QingyaRadius.sm),
                                  border: Border.all(
                                    color: widget.installed
                                        ? c.done.withValues(
                                            alpha: c.isDark ? 0.30 : 0.22,
                                          )
                                        : c.hairline,
                                    width: 0.7,
                                  ),
                                ),
                                alignment: Alignment.center,
                                child: Icon(
                                  skillSemanticIcon(
                                    item.slug,
                                    item.name,
                                    item.description,
                                  ),
                                  size: 17,
                                  color: widget.installed
                                      ? c.done
                                      : c.textSecondary,
                                ),
                              ),
                              const SizedBox(width: 11),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      item.name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 14,
                                        fontWeight: FontWeight.w600,
                                        color: c.textPrimary,
                                      ),
                                    ),
                                    const SizedBox(height: 2),
                                    Text(
                                      provenance,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: qingyaMonoStyle(
                                        size: 11.5,
                                        color: c.textTertiary,
                                        tabular: false,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(width: 10),
                              if (widget.installed)
                                McpTagPill(
                                  label: '已安装',
                                  color: c.done,
                                  background: c.doneSoft,
                                  icon: Icons.check_rounded,
                                )
                              else
                                McpSoftActionButton(
                                  label: '预检安装',
                                  compact: true,
                                  onTap: widget.onPreviewInstall,
                                ),
                            ],
                          ),
                          const SizedBox(height: 11),
                          Text(
                            hasDesc ? item.description.trim() : fallbackDesc,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12.5,
                              height: 1.48,
                              color: hasDesc ? c.textSecondary : c.textTertiary,
                            ),
                          ),
                          if (widget.expandHeight) const Spacer(),
                          const SizedBox(height: 11),
                          const QingyaDashedDivider(),
                          const SizedBox(height: 9),
                          Row(
                            children: [
                              Expanded(
                                child: Wrap(
                                  spacing: 6,
                                  runSpacing: 4,
                                  crossAxisAlignment: WrapCrossAlignment.center,
                                  children: [
                                    McpTagPill(
                                      label: item.market == kSkillMarketClawHub
                                          ? 'ClawHub'
                                          : item.market,
                                      color: c.textTertiary,
                                      background: c.surfaceSubtle,
                                    ),
                                    for (final tag in item.tags.take(2))
                                      McpTagPill(
                                        label: tag,
                                        color: c.textTertiary,
                                        background: c.surfaceSubtle.withValues(
                                          alpha: 0.6,
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                              if (item.installs > 0 || item.stars > 0) ...[
                                const SizedBox(width: 8),
                                Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    if (item.installs > 0) ...[
                                      Icon(
                                        Icons.download_outlined,
                                        size: 13,
                                        color: c.textTertiary,
                                      ),
                                      const SizedBox(width: 3),
                                      Text(
                                        formatCompactInt(item.installs),
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          color: c.textSecondary,
                                          fontFeatures: kTabularFigures,
                                        ),
                                      ),
                                    ],
                                    if (item.installs > 0 && item.stars > 0)
                                      const SizedBox(width: 10),
                                    if (item.stars > 0) ...[
                                      Icon(
                                        Icons.star_outline_rounded,
                                        size: 13.5,
                                        color: c.textTertiary,
                                      ),
                                      const SizedBox(width: 2),
                                      Text(
                                        formatCompactInt(item.stars),
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          color: c.textSecondary,
                                          fontFeatures: kTabularFigures,
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                              ],
                            ],
                          ),
                        ],
                      ),
                    );
                    return widget.expandHeight ? Expanded(child: inner) : inner;
                  }(),
                ],
              ),
            ),
          ),
      ),
    ),
    );
  }
}

/// 市场技能右侧详情预览面板：展示完整简介、仓库来源、安装标识与一键安全预检入口。
class _MarketSkillDetailPanel extends StatelessWidget {
  const _MarketSkillDetailPanel({
    required this.item,
    required this.installed,
  });

  final SkillSearchResult item;
  final bool installed;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final provenance = item.repo.trim().isNotEmpty
        ? item.repo.trim()
        : (item.author.trim().isNotEmpty ? '@${item.author.trim()}' : '');
    final marketLabel =
        item.market == kSkillMarketClawHub ? 'ClawHub' : item.market;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(22, 16, 22, 20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      width: 44,
                      height: 44,
                      decoration: BoxDecoration(
                        color: c.surfaceSubtle,
                        borderRadius: BorderRadius.circular(QingyaRadius.md),
                      ),
                      alignment: Alignment.center,
                      child: Icon(
                        skillSemanticIcon(
                          item.slug,
                          item.name,
                          item.description,
                        ),
                        size: 22,
                        color: c.textPrimary,
                      ),
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            item.name,
                            style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w700,
                              color: c.textPrimary,
                            ),
                          ),
                          if (provenance.isNotEmpty) ...[
                            const SizedBox(height: 3),
                            Text(
                              provenance,
                              style: qingyaMonoStyle(
                                size: 12,
                                color: c.textTertiary,
                                tabular: false,
                              ),
                            ),
                          ],
                          const SizedBox(height: 8),
                          Wrap(
                            spacing: 8,
                            runSpacing: 6,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              McpTagPill(
                                label: marketLabel,
                                color: c.textSecondary,
                                background: c.surfaceSubtle,
                              ),
                              if (installed)
                                McpTagPill(
                                  label: '已在技能库中',
                                  color: c.done,
                                  background: c.doneSoft,
                                  icon: Icons.check_rounded,
                                ),
                              if (item.installs > 0)
                                McpTagPill(
                                  label: '${formatCompactInt(item.installs)} 安装',
                                  color: c.textSecondary,
                                  background: c.surfaceSubtle,
                                  icon: Icons.download_outlined,
                                ),
                              if (item.stars > 0)
                                McpTagPill(
                                  label: '${formatCompactInt(item.stars)} 星标',
                                  color: c.textSecondary,
                                  background: c.surfaceSubtle,
                                  icon: Icons.star_outline_rounded,
                                ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 18),
                DashboardCard(
                  title: '技能说明',
                  child: SelectableText(
                    item.description.trim().isNotEmpty
                        ? item.description.trim()
                        : '该来源暂未提供摘要说明，可点击下方「安全预检并安装」直接拉取完整 SKILL.md 与文件清单进行审查。',
                    style: TextStyle(
                      fontSize: 13,
                      height: 1.6,
                      color: item.description.trim().isNotEmpty
                          ? c.textPrimary
                          : c.textSecondary,
                    ),
                  ),
                ),
                if (item.tags.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final tag in item.tags)
                        McpTagPill(
                          label: tag,
                          color: c.textSecondary,
                          background: c.surfaceSubtle,
                        ),
                    ],
                  ),
                ],
                const SizedBox(height: 12),
                DashboardCard(
                  title: '来源与安装信息',
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _DetailCopyRow(
                        label: '安装标识',
                        value: item.installSpec,
                        onCopy: () =>
                            copySkillText(context, '安装标识', item.installSpec),
                      ),
                      if (item.homepageUrl.trim().isNotEmpty) ...[
                        Divider(height: 16, color: c.divider),
                        _DetailCopyRow(
                          label: '详情主页',
                          value: item.homepageUrl.trim(),
                          onCopy: () => copySkillText(
                            context,
                            '主页链接',
                            item.homepageUrl.trim(),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
        Divider(height: 1, color: c.divider),
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 14),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              TextButton(
                onPressed: () => Navigator.of(context).pop(false),
                style: TextButton.styleFrom(
                  foregroundColor: c.textSecondary,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 8,
                  ),
                ),
                child: const Text('关闭'),
              ),
              const SizedBox(width: 8),
              McpSoftActionButton(
                label: installed ? '重新预检安装' : '安全预检并安装',
                icon: Icons.verified_user_outlined,
                primary: true,
                onTap: () => Navigator.of(context).pop(true),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _DetailCopyRow extends StatelessWidget {
  const _DetailCopyRow({
    required this.label,
    required this.value,
    required this.onCopy,
  });

  final String label;
  final String value;
  final VoidCallback onCopy;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Row(
      children: [
        SizedBox(
          width: 68,
          child: Text(
            label,
            style: TextStyle(fontSize: 12, color: c.textTertiary),
          ),
        ),
        Expanded(
          child: SelectableText(
            value,
            style: qingyaMonoStyle(
              size: 12,
              color: c.textPrimary,
              tabular: false,
            ),
          ),
        ),
        IconButton(
          tooltip: '复制$label',
          visualDensity: VisualDensity.compact,
          onPressed: onCopy,
          icon: Icon(
            Icons.copy_rounded,
            size: 15,
            color: c.textTertiary,
          ),
        ),
      ],
    );
  }
}

/// 安装前预检确认弹窗：展示 SKILL.md 预览、文件清单、安全检查结果、高危二次确认门禁与范围/代理勾选。
Future<bool?> showSkillInstallReviewDialog(
  BuildContext context, {
  required SkillFetchPreviewResponse preview,
  List<SkillMachineStatus> machines = const [],
  SkillMachineStatus? selectedMachine,
}) {
  return showQingyaAdaptiveSheet<bool>(
    context: context,
    desktopMaxWidth: 720,
    mobileHeightFactor: 0.92,
    expandMobileHeight: true,
    builder: (_) => _SkillInstallReviewBody(
      preview: preview,
      machines: machines,
      selectedMachine: selectedMachine,
    ),
  );
}

class _SkillInstallReviewBody extends ConsumerStatefulWidget {
  const _SkillInstallReviewBody({
    required this.preview,
    this.machines = const [],
    this.selectedMachine,
  });

  final SkillFetchPreviewResponse preview;
  final List<SkillMachineStatus> machines;
  final SkillMachineStatus? selectedMachine;

  @override
  ConsumerState<_SkillInstallReviewBody> createState() =>
      _SkillInstallReviewBodyState();
}

class _SkillInstallReviewBodyState
    extends ConsumerState<_SkillInstallReviewBody> {
  late final TextEditingController _slugCtrl = TextEditingController(
    text: widget.preview.suggestedSlug.isNotEmpty
        ? widget.preview.suggestedSlug
        : 'new-skill',
  );
  final TextEditingController _projectIdCtrl = TextEditingController();
  late String _targetMachineId = widget.selectedMachine?.machineId ??
      (widget.machines.isNotEmpty ? widget.machines.first.machineId : '');
  String _scope = kSkillScopeGlobal;
  String _deployMode = kSkillDeployModeAuto;
  bool _confirmHighRisk = false;
  bool _installing = false;
  String? _error;
  final Set<String> _targetClients = <String>{};

  @override
  void initState() {
    super.initState();
    final settings = ref.read(skillRepositoryProvider).settings;
    final managed = settings.managedClientsFor(_targetMachineId);
    _targetClients.addAll(managed);
  }

  @override
  void dispose() {
    _slugCtrl.dispose();
    _projectIdCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final slug = _slugCtrl.text.trim();
    if (!validSkillSlug(slug)) {
      setState(() => _error = '技能标识仅允许小写字母、数字、- 和 _');
      return;
    }
    final projectId = _projectIdCtrl.text.trim();
    if (_scope == kSkillScopeProject && projectId.isEmpty) {
      setState(() => _error = '项目级技能请填写或选择目标项目标识');
      return;
    }
    final targetMid = _targetMachineId.trim();
    if (_scope == kSkillScopeDeviceLocal && targetMid.isEmpty) {
      setState(() => _error = '仅本机技能请选择绑定的目标设备');
      return;
    }
    setState(() {
      _installing = true;
      _error = null;
    });
    final assignScope = normalizeSkillAssignmentScope(_scope);
    final req = SkillInstallRequest(
      slug: slug,
      name: widget.preview.name.isNotEmpty ? widget.preview.name : slug,
      description: widget.preview.description,
      scope: _scope,
      machineId: _scope == kSkillScopeDeviceLocal ? targetMid : '',
      projectId: _scope == kSkillScopeProject ? projectId : '',
      deployMode: _deployMode == kSkillDeployModeAuto ? '' : _deployMode,
      bundleSha256: widget.preview.bundle.sha256,
      treeSha256: widget.preview.bundle.treeSha256,
      origin: widget.preview.origin,
      audit: widget.preview.audit,
      allowHighRisk: _confirmHighRisk,
      assignments: [
        for (final cid in _targetClients)
          SkillAssignment(
            skillId: '',
            machineId: _scope == kSkillScopeDeviceLocal ? targetMid : '',
            clientId: cid,
            scope: assignScope,
            projectId: assignScope == kSkillScopeProject ? projectId : '',
            enabled: true,
          ),
      ],
    );
    final ok = await ref.read(skillRepositoryProvider.notifier).installSkill(
          req,
          markdownPreview: widget.preview.markdownBody,
          files: widget.preview.bundle.files,
        );
    if (!mounted) return;
    setState(() => _installing = false);
    if (ok) {
      Navigator.of(context).pop(true);
    } else {
      setState(() {
        _error = ref.read(skillRepositoryProvider).error ?? '安装技能未完成';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final preview = widget.preview;
    final highRisk = preview.audit.isHighRisk;
    final canInstall = !highRisk || _confirmHighRisk;
    final settings = ref.watch(
      skillRepositoryProvider.select((s) => s.settings),
    );
    final managedForMachine = settings.managedClientsFor(_targetMachineId);
    final availableClients = <String>{
      ...managedForMachine,
      ..._targetClients,
    }.toList()
      ..sort();

    return QingyaModalScaffold(
      title: '安装前安全预检 · ${preview.name}',
      subtitle:
          '${preview.bundle.fileCount} 个文件 · ${formatSkillBytes(preview.bundle.uncompressedBytes)}',
      headerTrailing: SkillAuditBadge(audit: preview.audit),
      errorText: _error,
      showFooter: false,
      scrollable: false,
      bodyPadding: EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(22, 14, 22, 18),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (preview.audit.hasFindings) ...[
                    Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: highRisk ? c.confirmSoft : c.workingSoft,
                        borderRadius: BorderRadius.circular(QingyaRadius.md),
                        border: Border.all(
                          color: (highRisk ? c.confirm : c.working)
                              .withValues(alpha: 0.35),
                        ),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            highRisk
                                ? '高危安全审计拦截（共 ${preview.audit.findings.length} 项）'
                                : '静态安全审计提示（共 ${preview.audit.findings.length} 项）',
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w700,
                              color: highRisk ? c.confirm : c.working,
                            ),
                          ),
                          const SizedBox(height: 6),
                          for (final f in preview.audit.findings)
                            Padding(
                              padding: const EdgeInsets.only(bottom: 6),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    '• [${skillAuditSeverityLabel(f.severity)}] ${skillAuditFindingTitle(f)}',
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w600,
                                      color: c.textPrimary,
                                    ),
                                  ),
                                  if (f.filePath.isNotEmpty ||
                                      f.snippet.isNotEmpty)
                                    Text(
                                      '  ${f.filePath}${f.line > 0 ? ':${f.line}' : ''} ${f.snippet}',
                                      style: qingyaMonoStyle(
                                        size: 11,
                                        color: c.textSecondary,
                                        tabular: false,
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          if (highRisk)
                            Material(
                              type: MaterialType.transparency,
                              child: InkWell(
                                key: const ValueKey('skill_high_risk_confirm'),
                                borderRadius:
                                    BorderRadius.circular(QingyaRadius.sm),
                                onTap: () => setState(
                                  () => _confirmHighRisk = !_confirmHighRisk,
                                ),
                                child: Padding(
                                  padding:
                                      const EdgeInsets.symmetric(vertical: 4),
                                  child: Row(
                                    children: [
                                      Checkbox(
                                        value: _confirmHighRisk,
                                        visualDensity: VisualDensity.compact,
                                        onChanged: (v) => setState(
                                          () => _confirmHighRisk = v == true,
                                        ),
                                      ),
                                      const SizedBox(width: 4),
                                      Expanded(
                                        child: Text(
                                          '我已逐条审查上述高危风险明细，确认放行并继续安装',
                                          style: TextStyle(
                                            fontSize: 12.5,
                                            fontWeight: FontWeight.w600,
                                            color: c.confirm,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 12),
                  ],
                  DashboardCard(
                    title: 'SKILL.md 预览',
                    child: QingyaMarkdownView(
                      data: preview.markdownBody,
                      compact: true,
                      showSourceToggle: true,
                      emptyPlaceholder: '归档中未包含 SKILL.md 预览正文',
                    ),
                  ),
                  if (preview.bundle.files.isNotEmpty) ...[
                    const SizedBox(height: 12),
                    DashboardCard(
                      title: '文件清单 (${preview.bundle.files.length})',
                      child: Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          for (final f in preview.bundle.files)
                            McpTagPill(
                              label:
                                  '${f.path} (${formatSkillBytes(f.size)})',
                              color: c.textSecondary,
                              background: c.surfaceSubtle,
                              mono: true,
                            ),
                        ],
                      ),
                    ),
                  ],
                  const SizedBox(height: 12),
                  DashboardCard(
                    title: '安装范围与目标代理',
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.end,
                          children: [
                            Expanded(
                              child: QingyaFormField(
                                label: '技能标识',
                                controller: _slugCtrl,
                                monospace: true,
                                onChanged: (_) {
                                  if (_error != null) {
                                    setState(() => _error = null);
                                  }
                                },
                              ),
                            ),
                            const SizedBox(width: 12),
                            SegmentedToggle<String>(
                              compact: true,
                              value: _scope,
                              options: const [
                                (kSkillScopeGlobal, '全设备'),
                                (kSkillScopeDeviceLocal, '仅本机'),
                                (kSkillScopeProject, '项目级'),
                              ],
                              onChanged: (v) => setState(() => _scope = v),
                            ),
                          ],
                        ),
                        if (_scope == kSkillScopeDeviceLocal &&
                            widget.machines.isNotEmpty) ...[
                          const SizedBox(height: 12),
                          QingyaOptionPills<String>(
                            label: '绑定设备',
                            value: _targetMachineId,
                            options: [
                              for (final m in widget.machines)
                                (m.machineId, m.displayName),
                            ],
                            onChanged: (v) =>
                                setState(() => _targetMachineId = v),
                          ),
                        ],
                        if (_scope == kSkillScopeProject) ...[
                          const SizedBox(height: 12),
                          Builder(
                            builder: (_) {
                              final projects = ref
                                      .watch(mcpGatewayRepositoryProvider)
                                      .config
                                      ?.projects ??
                                  const [];
                              return Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  if (projects.isNotEmpty) ...[
                                    Wrap(
                                      spacing: 6,
                                      runSpacing: 6,
                                      children: [
                                        for (final p in projects)
                                          FilterPill(
                                            label: p.name.isNotEmpty
                                                ? '${p.name} (${p.id})'
                                                : p.id,
                                            selected:
                                                _projectIdCtrl.text.trim() ==
                                                    p.id,
                                            onTap: () => setState(
                                              () => _projectIdCtrl.text = p.id,
                                            ),
                                          ),
                                      ],
                                    ),
                                    const SizedBox(height: 8),
                                  ],
                                  TextField(
                                    key: const ValueKey(
                                      'skill_install_project_id_input',
                                    ),
                                    controller: _projectIdCtrl,
                                    onChanged: (_) => setState(() {
                                      _error = null;
                                    }),
                                    style: qingyaMonoStyle(
                                      size: 12.5,
                                      color: c.textPrimary,
                                      tabular: false,
                                    ),
                                    decoration: InputDecoration(
                                      isDense: true,
                                      filled: true,
                                      fillColor: c.isDark
                                          ? c.scaffold
                                          : c.scaffold.withValues(alpha: 0.72),
                                      hintText: '目标项目标识（如 agent-status）',
                                      contentPadding:
                                          const EdgeInsets.symmetric(
                                        horizontal: 11,
                                        vertical: 10,
                                      ),
                                      enabledBorder: OutlineInputBorder(
                                        borderRadius: BorderRadius.circular(
                                          QingyaRadius.sm,
                                        ),
                                        borderSide: BorderSide(
                                          color: c.hairline,
                                          width: 0.85,
                                        ),
                                      ),
                                      focusedBorder: OutlineInputBorder(
                                        borderRadius: BorderRadius.circular(
                                          QingyaRadius.sm,
                                        ),
                                        borderSide: BorderSide(
                                          color: c.primary,
                                          width: 1.25,
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              );
                            },
                          ),
                        ],
                        if (availableClients.isNotEmpty) ...[
                          const SizedBox(height: 12),
                          Text(
                            '同步到以下编码代理',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w500,
                              color: c.textSecondary,
                            ),
                          ),
                          const SizedBox(height: 6),
                          Wrap(
                            spacing: 6,
                            runSpacing: 6,
                            children: [
                              for (final cid in availableClients)
                                FilterPill(
                                  label: skillClientDisplayName(cid),
                                  agent: skillClientAgentSlug(cid),
                                  selected: _targetClients.contains(cid),
                                  onTap: () {
                                    setState(() {
                                      if (!_targetClients.add(cid)) {
                                        _targetClients.remove(cid);
                                      }
                                    });
                                  },
                                ),
                            ],
                          ),
                        ],
                        const SizedBox(height: 12),
                        QingyaOptionPills<String>(
                          label: '分发方式',
                          value: _deployMode,
                          options: const [
                            (kSkillDeployModeAuto, '自适应'),
                            (kSkillDeployModeSymlink, '软链'),
                            (kSkillDeployModeCopy, '副本'),
                          ],
                          onChanged: (v) => setState(() => _deployMode = v),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
          Divider(height: 1, color: c.divider),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 11, 20, 14),
            child: Row(
              children: [
                if (highRisk && !_confirmHighRisk)
                  Expanded(
                    child: Text(
                      '请先勾选上方高危风险放行确认后再安装',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                        color: c.confirm,
                      ),
                    ),
                  )
                else
                  const Spacer(),
                TextButton(
                  onPressed: _installing
                      ? null
                      : () => Navigator.of(context).pop(false),
                  style: TextButton.styleFrom(
                    foregroundColor: c.textSecondary,
                    padding:
                        const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                  ),
                  child: const Text('取消'),
                ),
                const SizedBox(width: 8),
                McpSoftActionButton(
                  key: const ValueKey('skill_confirm_install_btn'),
                  label: highRisk ? '放行并安装' : '确认安装',
                  icon: Icons.download_done_rounded,
                  primary: !highRisk,
                  danger: highRisk,
                  loading: _installing,
                  onTap: (!canInstall || _installing)
                      ? null
                      : () => unawaited(_submit()),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _SkillSourceEditorSheet extends ConsumerStatefulWidget {
  const _SkillSourceEditorSheet({
    this.existing,
    required this.machines,
  });

  final SkillSource? existing;
  final List<SkillMachineStatus> machines;

  @override
  ConsumerState<_SkillSourceEditorSheet> createState() =>
      _SkillSourceEditorSheetState();
}

class _SkillSourceEditorSheetState
    extends ConsumerState<_SkillSourceEditorSheet> {
  late final _nameCtrl =
      TextEditingController(text: widget.existing?.name ?? '');
  late final _urlCtrl =
      TextEditingController(text: widget.existing?.repoUrl ?? '');
  late final _branchCtrl =
      TextEditingController(text: widget.existing?.defaultBranch ?? 'main');
  late final _secretCtrl =
      TextEditingController(text: widget.existing?.secretName ?? '');
  final _tokenCtrl = TextEditingController();
  late bool _allowPrivateNet = widget.existing?.allowPrivateNet ?? true;
  late String _fetcherMachineId = widget.existing?.fetcherMachineId ?? '';
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _nameCtrl.dispose();
    _urlCtrl.dispose();
    _branchCtrl.dispose();
    _secretCtrl.dispose();
    _tokenCtrl.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_nameCtrl.text.trim().isEmpty) {
      setState(() => _error = '请填写私有源名称');
      return;
    }
    if (_urlCtrl.text.trim().isEmpty) {
      setState(() => _error = '请填写 Git 仓库地址');
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    final src = SkillSource(
      id: widget.existing?.id ?? '',
      name: _nameCtrl.text.trim(),
      kind: kSkillSourceKindPrivateGit,
      repoUrl: _urlCtrl.text.trim(),
      defaultBranch: _branchCtrl.text.trim().isEmpty
          ? 'main'
          : _branchCtrl.text.trim(),
      secretName: _secretCtrl.text.trim(),
      authType: _secretCtrl.text.trim().isNotEmpty ||
              _tokenCtrl.text.trim().isNotEmpty
          ? kSkillSourceAuthToken
          : kSkillSourceAuthNone,
      allowPrivateNet: _allowPrivateNet,
      fetcherMachineId: _fetcherMachineId,
      enabled: true,
    );
    final ok = await ref.read(skillRepositoryProvider.notifier).upsertSource(
          src,
          writeOnlyToken: _tokenCtrl.text.trim(),
        );
    if (!mounted) return;
    setState(() => _saving = false);
    if (ok) {
      Navigator.of(context).pop(true);
    } else {
      setState(() {
        _error = ref.read(skillRepositoryProvider).error ?? '保存私有源失败';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final fetcherOptions = <(String, String)>[
      const ('', '服务端直连'),
      for (final m in widget.machines) (m.machineId, '经 ${m.displayName} 拉取'),
    ];

    return QingyaModalScaffold(
      title: widget.existing == null ? '添加私有 Git 技能源' : '编辑私有 Git 技能源',
      subtitle: '支持复用中心加密密钥保护访问令牌，并可指定内网设备中转拉取',
      errorText: _error,
      confirmLabel: '保存私有源',
      confirmLoading: _saving,
      onConfirm: _saving ? null : () => unawaited(_save()),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          QingyaFormField(
            label: '私有源名称',
            controller: _nameCtrl,
            hintText: '如 团队内部技能库',
            onChanged: (_) {
              if (_error != null) setState(() => _error = null);
            },
          ),
          const SizedBox(height: 14),
          QingyaFormField(
            label: 'Git 仓库地址',
            controller: _urlCtrl,
            hintText: 'https://git.corp.local/team/skills.git',
            monospace: true,
            onChanged: (_) {
              if (_error != null) setState(() => _error = null);
            },
          ),
          const SizedBox(height: 14),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: QingyaFormField(
                  label: '默认分支',
                  controller: _branchCtrl,
                  hintText: 'main',
                  monospace: true,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: QingyaFormField(
                  label: '引用密钥名',
                  trailingHint: '选填',
                  controller: _secretCtrl,
                  hintText: 'CORP_GIT_TOKEN',
                  monospace: true,
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          QingyaFormField(
            label: '访问令牌',
            trailingHint: '留空沿用密钥库，保存后不回显',
            controller: _tokenCtrl,
            obscureText: true,
            monospace: true,
          ),
          const SizedBox(height: 14),
          QingyaSwitchRow(
            title: '允许访问内网或私网地址',
            value: _allowPrivateNet,
            compact: true,
            onChanged: (v) => setState(() => _allowPrivateNet = v),
          ),
          if (widget.machines.isNotEmpty) ...[
            const SizedBox(height: 14),
            QingyaOptionPills<String>(
              label: '仓库拉取节点',
              value: fetcherOptions.any((e) => e.$1 == _fetcherMachineId)
                  ? _fetcherMachineId
                  : '',
              options: fetcherOptions,
              onChanged: (v) => setState(() => _fetcherMachineId = v),
            ),
          ],
        ],
      ),
    );
  }
}
