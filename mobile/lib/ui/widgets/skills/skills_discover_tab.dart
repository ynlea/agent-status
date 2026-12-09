import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../data/models/skill_models.dart';
import '../../../data/repo/mcp_repository.dart';
import '../../../data/repo/skill_repository.dart';
import '../../../theme/qingya_theme.dart';
import '../common/dashboard_card.dart';
import '../common/desktop_only_hint_card.dart';
import '../common/glass_surface.dart';
import '../common/qingya_markdown_view.dart';
import '../empty_state.dart';
import '../mcp/mcp_common_widgets.dart';
import 'skill_common_widgets.dart';

/// Tab 2（发现安装）：
/// - 手机端收口为轻量桌面端引导提示（`QingyaDesktopOnlyHintCard`）
/// - 桌面端开放万能粘贴解析、本地归档/目录导入、可关闭在线市场搜索（skills.sh / ClawHub）与私有 Git 源管理
/// - 安装前统一弹出「预检确认弹窗」，高危审计项默认拦截直至显式勾选二次确认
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
  final _pasteCtrl = TextEditingController();
  final _archivePathCtrl = TextEditingController();
  final _marketSearchCtrl = TextEditingController();
  String _fetcherMachineId = '';
  String _marketSource = 'all';

  @override
  void dispose() {
    _pasteCtrl.dispose();
    _archivePathCtrl.dispose();
    _marketSearchCtrl.dispose();
    super.dispose();
  }

  Future<void> _previewAndInstall({
    required String input,
    String sourceId = '',
    String subpath = '',
    String fetcherMachineId = '',
  }) async {
    final trimmed = input.trim();
    if (trimmed.isEmpty) return;
    final repo = ref.read(skillRepositoryProvider.notifier);
    final preview = await repo.previewFetch(
      SkillFetchRequest(
        sourceInput: trimmed,
        sourceId: sourceId,
        subpath: subpath,
        fetcherMachineId: fetcherMachineId,
      ),
    );
    if (!mounted || preview == null) return;
    if (preview.availablePaths.isNotEmpty && preview.bundle.sha256.isEmpty) {
      final pickedPath = await _showSubpathPickerSheet(preview.availablePaths);
      if (!mounted || pickedPath == null || pickedPath.trim().isEmpty) return;
      await _previewAndInstall(
        input: trimmed,
        sourceId: sourceId,
        subpath: pickedPath.trim(),
        fetcherMachineId: fetcherMachineId,
      );
      return;
    }
    await _openInstallReview(preview);
  }

  Future<String?> _showSubpathPickerSheet(List<String> paths) {
    return showQingyaAdaptiveSheet<String>(
      context: context,
      desktopMaxWidth: 480,
      builder: (ctx) {
        final c = ctx.qingya;
        return Material(
          type: MaterialType.transparency,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 18),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  '选择仓库中的目标技能子目录',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                    color: c.textPrimary,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  '检测到该仓库包含 ${paths.length} 个候选技能目录，请选择要预览与安装的子路径。',
                  style: TextStyle(fontSize: 12, color: c.textTertiary),
                ),
                const SizedBox(height: 12),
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
                          Icon(
                            Icons.folder_outlined,
                            size: 16,
                            color: c.primary,
                          ),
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
                const SizedBox(height: 10),
                Align(
                  alignment: Alignment.centerRight,
                  child: McpSoftActionButton(
                    label: '取消',
                    compact: true,
                    onTap: () => Navigator.of(ctx).pop(),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Future<void> _uploadLocalArchive() async {
    final path = _archivePathCtrl.text.trim();
    if (path.isEmpty) return;
    final repo = ref.read(skillRepositoryProvider.notifier);
    final lower = path.toLowerCase();
    final SkillFetchPreviewResponse? preview;
    if (lower.endsWith('.zip') ||
        lower.endsWith('.tar.gz') ||
        lower.endsWith('.tgz')) {
      preview = await repo.uploadArchivePreviewFromPath(path);
    } else {
      final mid = widget.selectedMachine?.machineId ?? '';
      preview = await repo.previewFetch(
        SkillFetchRequest(
          sourceInput: path,
          fetcherMachineId: mid,
        ),
      );
    }
    if (!mounted || preview == null) return;
    await _openInstallReview(preview);
  }

  Future<void> _openInstallReview(SkillFetchPreviewResponse preview) async {
    final installed = await showSkillInstallReviewDialog(
      context,
      preview: preview,
      machines: widget.machines,
      selectedMachine: widget.selectedMachine,
    );
    if (!mounted || installed != true) return;
    _pasteCtrl.clear();
    _archivePathCtrl.clear();
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text('已安装技能「${preview.name}」')));
  }

  Future<void> _openSourceEditor({SkillSource? existing}) async {
    final saved = await showQingyaAdaptiveSheet<bool>(
      context: context,
      desktopMaxWidth: 520,
      builder: (_) => _SkillSourceEditorSheet(
        existing: existing,
        machines: widget.machines,
      ),
    );
    if (!mounted || saved != true) return;
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(existing == null ? '已添加私有 Git 源' : '已更新私有 Git 源'),
        ),
      );
  }

  Future<void> _deleteSource(SkillSource source) async {
    final ok = await showMcpConfirmDialog(
      context,
      title: '删除私有 Git 源',
      message: '确定删除私有源「${source.name}」吗？已安装技能不会被删除。',
      confirmLabel: '确认删除',
      danger: true,
    );
    if (!ok || !mounted) return;
    await ref.read(skillRepositoryProvider.notifier).deleteSource(source.id);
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
            title: '发现与安装技能请在轻芽桌面端操作',
            message:
                '为确保静态安全审计审查、高危二次确认与本地归档上传体验一致，新增安装、压缩包导入与私有 Git 源管理仅在桌面端开放。',
          ),
        ],
      );
    }

    final repo = ref.read(skillRepositoryProvider.notifier);
    final settings = widget.state.settings;
    final onlineMachines = widget.machines.where((m) => m.online).toList();
    final busy = widget.state.busyHint != null;
    final marketResp = widget.state.discoverResponse;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 1. 万能粘贴解析安装
        DashboardCard(
          title: '万能来源粘贴安装',
          subtitle:
              '支持 owner/repo、owner/repo@skill、Git 仓库地址与 npx skills add 命令，自动执行静态安全预检',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      key: const ValueKey('skill_paste_input'),
                      controller: _pasteCtrl,
                      style: TextStyle(fontSize: 13.5, color: c.textPrimary),
                      onSubmitted: (v) => unawaited(
                        _previewAndInstall(
                          input: v,
                          fetcherMachineId: _fetcherMachineId,
                        ),
                      ),
                      decoration: InputDecoration(
                        hintText:
                            '例如：anthropics/skills@frontend-craft 或 npx skills add owner/repo',
                        hintStyle:
                            TextStyle(fontSize: 12.5, color: c.textTertiary),
                        prefixIcon: Icon(
                          Icons.link_rounded,
                          size: 18,
                          color: c.textTertiary,
                        ),
                        isDense: true,
                        filled: true,
                        fillColor: c.surfaceSubtle.withValues(alpha: 0.55),
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 11,
                        ),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(QingyaRadius.sm),
                          borderSide: BorderSide(color: c.hairline),
                        ),
                        enabledBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(QingyaRadius.sm),
                          borderSide: BorderSide(color: c.hairline),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  McpSoftActionButton(
                    label: '解析并预检',
                    icon: Icons.verified_user_outlined,
                    primary: true,
                    loading: busy,
                    onTap: busy
                        ? null
                        : () => unawaited(
                              _previewAndInstall(
                                input: _pasteCtrl.text,
                                fetcherMachineId: _fetcherMachineId,
                              ),
                            ),
                  ),
                ],
              ),
              if (onlineMachines.isNotEmpty) ...[
                const SizedBox(height: 10),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      '拉取链路：',
                      style: TextStyle(fontSize: 12, color: c.textTertiary),
                    ),
                    FilterPill(
                      label: '中心服务端直拉（公网优先）',
                      selected: _fetcherMachineId.isEmpty,
                      onTap: () => setState(() => _fetcherMachineId = ''),
                    ),
                    for (final m in onlineMachines)
                      FilterPill(
                        label: '经 ${m.displayName} 中转（内网可达）',
                        selected: _fetcherMachineId == m.machineId,
                        onTap: () =>
                            setState(() => _fetcherMachineId = m.machineId),
                      ),
                  ],
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 14),

        // 2. 本地压缩包 / 目录导入
        DashboardCard(
          title: '本地压缩包 / 目录导入',
          subtitle:
              '支持 .zip / .tar.gz（上限 20 MiB / 500 文件，自动阻断 Zip-Slip 与越界软链）或本机目录路径',
          child: Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _archivePathCtrl,
                  style: qingyaMonoStyle(
                    size: 12.5,
                    color: c.textPrimary,
                    tabular: false,
                  ),
                  decoration: InputDecoration(
                    hintText: '/path/to/my-skill.tar.gz 或 /path/to/skill-dir',
                    hintStyle: TextStyle(fontSize: 12.5, color: c.textTertiary),
                    prefixIcon: Icon(
                      Icons.folder_zip_outlined,
                      size: 18,
                      color: c.textTertiary,
                    ),
                    isDense: true,
                    filled: true,
                    fillColor: c.surfaceSubtle.withValues(alpha: 0.55),
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(QingyaRadius.sm),
                      borderSide: BorderSide(color: c.hairline),
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(QingyaRadius.sm),
                      borderSide: BorderSide(color: c.hairline),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              McpSoftActionButton(
                label: '上传预检',
                icon: Icons.upload_file_outlined,
                onTap: busy ? null : () => unawaited(_uploadLocalArchive()),
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),

        // 3. 在线公开市场搜索（可关闭）
        DashboardCard(
          title: '在线技能市场检索',
          subtitle: '聚合 skills.sh 与 ClawHub 公开索引，安装前同样经由服务端下载并静态审计',
          trailing: TextButton(
            onPressed: () => navigateToSkillSettings(context),
            child: Text(
              settings.enablePublicMarkets ? '市场设置' : '已关闭 · 去开启',
              style: const TextStyle(fontSize: 12),
            ),
          ),
          child: !settings.enablePublicMarkets
              ? EmptyState(
                  compact: true,
                  icon: Icons.cloud_off_rounded,
                  title: '在线市场检索已关闭',
                  subtitle: '当前处于离线/隐私优先模式；可随时在「设置 › 技能管理」中重新开启。',
                  action: McpSoftActionButton(
                    label: '前往设置',
                    compact: true,
                    onTap: () => navigateToSkillSettings(context),
                  ),
                )
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: _marketSearchCtrl,
                            onSubmitted: (q) => unawaited(
                              repo.searchMarkets(
                                query: q,
                                source: _marketSource,
                              ),
                            ),
                            style: TextStyle(
                              fontSize: 13.5,
                              color: c.textPrimary,
                            ),
                            decoration: InputDecoration(
                              hintText: '输入关键词搜索 skills.sh / ClawHub...',
                              hintStyle: TextStyle(
                                fontSize: 12.5,
                                color: c.textTertiary,
                              ),
                              prefixIcon: Icon(
                                Icons.search_rounded,
                                size: 18,
                                color: c.textTertiary,
                              ),
                              isDense: true,
                              filled: true,
                              fillColor: c.surfaceSubtle.withValues(alpha: 0.55),
                              contentPadding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 10,
                              ),
                              border: OutlineInputBorder(
                                borderRadius:
                                    BorderRadius.circular(QingyaRadius.sm),
                                borderSide: BorderSide(color: c.hairline),
                              ),
                              enabledBorder: OutlineInputBorder(
                                borderRadius:
                                    BorderRadius.circular(QingyaRadius.sm),
                                borderSide: BorderSide(color: c.hairline),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        SegmentedToggle<String>(
                          compact: true,
                          value: _marketSource,
                          options: const [
                            ('all', '全部'),
                            (kSkillMarketSkillsSh, 'skills.sh'),
                            (kSkillMarketClawHub, 'ClawHub'),
                          ],
                          onChanged: (src) =>
                              setState(() => _marketSource = src),
                        ),
                        const SizedBox(width: 8),
                        McpSoftActionButton(
                          label: '搜索',
                          icon: Icons.travel_explore_rounded,
                          loading: widget.state.discoverLoading,
                          onTap: () => unawaited(
                            repo.searchMarkets(
                              query: _marketSearchCtrl.text,
                              source: _marketSource,
                            ),
                          ),
                        ),
                      ],
                    ),
                    if (marketResp != null) ...[
                      const SizedBox(height: 12),
                      if (marketResp.items.isEmpty)
                        Text(
                          '未检索到匹配的公开技能，请尝试更换关键词。',
                          style: TextStyle(fontSize: 12.5, color: c.textTertiary),
                        )
                      else
                        for (var i = 0; i < marketResp.items.length; i++) ...[
                          if (i > 0) Divider(height: 1, color: c.divider),
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 10),
                            child: Row(
                              children: [
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Row(
                                        children: [
                                          Text(
                                            marketResp.items[i].name,
                                            style: TextStyle(
                                              fontSize: 13.5,
                                              fontWeight: FontWeight.w600,
                                              color: c.textPrimary,
                                            ),
                                          ),
                                          const SizedBox(width: 6),
                                          McpTagPill(
                                            label: marketResp.items[i].market,
                                            color: c.primary,
                                            background: c.primarySoft,
                                          ),
                                          if (marketResp.items[i].stars > 0) ...[
                                            const SizedBox(width: 6),
                                            Text(
                                              '★ ${marketResp.items[i].stars}',
                                              style: TextStyle(
                                                fontSize: 11.5,
                                                color: c.textTertiary,
                                              ),
                                            ),
                                          ],
                                        ],
                                      ),
                                      if (marketResp
                                          .items[i].description.isNotEmpty) ...[
                                        const SizedBox(height: 3),
                                        Text(
                                          marketResp.items[i].description,
                                          maxLines: 2,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 12,
                                            color: c.textSecondary,
                                          ),
                                        ),
                                      ],
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 10),
                                McpSoftActionButton(
                                  label: '预检安装',
                                  compact: true,
                                  primary: true,
                                  onTap: () => unawaited(
                                    _previewAndInstall(
                                      input: marketResp.items[i].installSpec,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                    ],
                  ],
                ),
        ),
        const SizedBox(height: 14),

        // 4. 自定义私有 Git 源管理
        DashboardCard(
          title: '自定义私有 Git 源',
          subtitle: '复用中心 AES-256-GCM 密钥库保护令牌，支持指定内网可达监测端中转拉取',
          trailing: McpSoftActionButton(
            label: '添加私有源',
            icon: Icons.add_rounded,
            compact: true,
            onTap: () => unawaited(_openSourceEditor()),
          ),
          child: widget.state.sources.isEmpty
              ? Text(
                  '尚未配置私有 Git 技能仓库。',
                  style: TextStyle(fontSize: 12.5, color: c.textTertiary),
                )
              : Column(
                  children: [
                    for (var i = 0; i < widget.state.sources.length; i++) ...[
                      if (i > 0) Divider(height: 1, color: c.divider),
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 10),
                        child: Row(
                          children: [
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      Text(
                                        widget.state.sources[i].name,
                                        style: TextStyle(
                                          fontSize: 13.5,
                                          fontWeight: FontWeight.w600,
                                          color: c.textPrimary,
                                        ),
                                      ),
                                      const SizedBox(width: 6),
                                      if (widget
                                          .state.sources[i].allowPrivateNet)
                                        McpTagPill(
                                          label: '内网源',
                                          color: c.working,
                                          background: c.workingSoft,
                                        ),
                                      if (widget.state.sources[i].secretName
                                          .isNotEmpty) ...[
                                        const SizedBox(width: 6),
                                        McpTagPill(
                                          label:
                                              '密钥 ${widget.state.sources[i].secretName}',
                                          color: c.textSecondary,
                                          background: c.surfaceSubtle,
                                          mono: true,
                                        ),
                                      ],
                                    ],
                                  ),
                                  const SizedBox(height: 3),
                                  Text(
                                    widget.state.sources[i].repoUrl,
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
                            const SizedBox(width: 8),
                            McpSoftActionButton(
                              label: '拉取',
                              compact: true,
                              onTap: () => unawaited(
                                _previewAndInstall(
                                  input: widget.state.sources[i].repoUrl,
                                  sourceId: widget.state.sources[i].id,
                                  fetcherMachineId:
                                      widget.state.sources[i].fetcherMachineId,
                                ),
                              ),
                            ),
                            const SizedBox(width: 6),
                            IconButton(
                              tooltip: '编辑私有源',
                              visualDensity: VisualDensity.compact,
                              onPressed: () => unawaited(
                                _openSourceEditor(
                                  existing: widget.state.sources[i],
                                ),
                              ),
                              icon: Icon(
                                Icons.edit_outlined,
                                size: 16,
                                color: c.textSecondary,
                              ),
                            ),
                            IconButton(
                              tooltip: '删除私有源',
                              visualDensity: VisualDensity.compact,
                              onPressed: () => unawaited(
                                _deleteSource(widget.state.sources[i]),
                              ),
                              icon: Icon(
                                Icons.delete_outline_rounded,
                                size: 16,
                                color: c.confirm,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ],
                ),
        ),
      ],
    );
  }
}

/// 安装前预检确认弹窗：展示 SKILL.md 渲染、文件清单、静态安全审计分级明细、高危二次确认门禁与作用域/代理勾选。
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
  final Set<String> _targetClients = <String>{'claude-code', 'codex'};

  @override
  void initState() {
    super.initState();
    final detected = widget.selectedMachine?.clients ?? const [];
    if (detected.isNotEmpty) {
      _targetClients
        ..clear()
        ..addAll(detected.map((e) => e.clientId));
    }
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
      ScaffoldMessenger.maybeOf(context)
        ?..hideCurrentSnackBar()
        ..showSnackBar(
          const SnackBar(content: Text('技能 slug 仅允许小写字母、数字、- 和 _')),
        );
      return;
    }
    final projectId = _projectIdCtrl.text.trim();
    if (_scope == kSkillScopeProject && projectId.isEmpty) {
      ScaffoldMessenger.maybeOf(context)
        ?..hideCurrentSnackBar()
        ..showSnackBar(
          const SnackBar(content: Text('项目级技能必须指定逻辑项目 ID')),
        );
      return;
    }
    final targetMid = _targetMachineId.trim();
    if (_scope == kSkillScopeDeviceLocal && targetMid.isEmpty) {
      ScaffoldMessenger.maybeOf(context)
        ?..hideCurrentSnackBar()
        ..showSnackBar(
          const SnackBar(content: Text('仅本机技能必须指定目标设备')),
        );
      return;
    }
    setState(() => _installing = true);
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
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final preview = widget.preview;
    final highRisk = preview.audit.isHighRisk;
    final canInstall = !highRisk || _confirmHighRisk;
    final availableClients = <String>{
      ..._targetClients,
      'claude-code',
      'codex',
      'antigravity',
      'cursor',
      'opencode',
    }.toList()
      ..sort();

    return Material(
      type: MaterialType.transparency,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 16, 12),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '安装前安全预检 · ${preview.name}',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                          color: c.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        '${preview.bundle.fileCount} 个文件 · ${formatSkillBytes(preview.bundle.uncompressedBytes)}',
                        style: TextStyle(fontSize: 12, color: c.textTertiary),
                      ),
                    ],
                  ),
                ),
                SkillAuditBadge(audit: preview.audit),
                const SizedBox(width: 6),
                IconButton(
                  onPressed: () => Navigator.of(context).pop(false),
                  icon: Icon(
                    Icons.close_rounded,
                    size: 18,
                    color: c.textSecondary,
                  ),
                ),
              ],
            ),
          ),
          Divider(height: 1, color: c.divider),
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 14, 20, 18),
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
                                    '• [${skillAuditSeverityLabel(f.severity)}] ${f.title}',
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
                    title: '落库配置与目标代理',
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: TextField(
                                controller: _slugCtrl,
                                style: qingyaMonoStyle(
                                  size: 13,
                                  color: c.textPrimary,
                                  tabular: false,
                                ),
                                decoration: InputDecoration(
                                  labelText: '技能标识 (slug)',
                                  isDense: true,
                                  border: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(
                                      QingyaRadius.sm,
                                    ),
                                  ),
                                ),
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
                          const SizedBox(height: 10),
                          Wrap(
                            spacing: 6,
                            runSpacing: 6,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              Text(
                                '绑定设备：',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: c.textTertiary,
                                ),
                              ),
                              for (final m in widget.machines)
                                FilterPill(
                                  label: m.displayName,
                                  selected: _targetMachineId == m.machineId,
                                  onTap: () => setState(
                                    () => _targetMachineId = m.machineId,
                                  ),
                                ),
                            ],
                          ),
                        ],
                        if (_scope == kSkillScopeProject) ...[
                          const SizedBox(height: 10),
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
                                    onChanged: (_) => setState(() {}),
                                    style: qingyaMonoStyle(
                                      size: 13,
                                      color: c.textPrimary,
                                      tabular: false,
                                    ),
                                    decoration: InputDecoration(
                                      labelText: '逻辑项目 ID（必填）',
                                      hintText: '例如：agent-status',
                                      isDense: true,
                                      border: OutlineInputBorder(
                                        borderRadius: BorderRadius.circular(
                                          QingyaRadius.sm,
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              );
                            },
                          ),
                        ],
                        const SizedBox(height: 10),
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
                        const SizedBox(height: 10),
                        Row(
                          children: [
                            Text(
                              '落盘策略：',
                              style: TextStyle(
                                fontSize: 12,
                                color: c.textTertiary,
                              ),
                            ),
                            SegmentedToggle<String>(
                              compact: true,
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
                McpSoftActionButton(
                  label: '取消',
                  compact: true,
                  onTap: _installing
                      ? null
                      : () => Navigator.of(context).pop(false),
                ),
                const SizedBox(width: 8),
                McpSoftActionButton(
                  key: const ValueKey('skill_confirm_install_btn'),
                  label: highRisk ? '放行并安装' : '确认安装',
                  icon: Icons.download_done_rounded,
                  primary: !highRisk,
                  danger: highRisk,
                  loading: _installing,
                  compact: true,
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
    if (_nameCtrl.text.trim().isEmpty || _urlCtrl.text.trim().isEmpty) return;
    setState(() => _saving = true);
    final src = SkillSource(
      id: widget.existing?.id ?? '',
      name: _nameCtrl.text.trim(),
      kind: kSkillSourceKindPrivateGit,
      repoUrl: _urlCtrl.text.trim(),
      defaultBranch: _branchCtrl.text.trim(),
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
    if (ok) Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Material(
      type: MaterialType.transparency,
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 18),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              widget.existing == null ? '添加私有 Git 技能源' : '编辑私有 Git 技能源',
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w700,
                color: c.textPrimary,
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _nameCtrl,
              decoration: const InputDecoration(
                labelText: '源名称',
                hintText: '如：公司内网技能库',
                isDense: true,
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _urlCtrl,
              decoration: const InputDecoration(
                labelText: 'Git 仓库地址',
                hintText: 'https://git.corp.local/team/skills.git',
                isDense: true,
              ),
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _branchCtrl,
                    decoration: const InputDecoration(
                      labelText: '默认分支',
                      isDense: true,
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: TextField(
                    controller: _secretCtrl,
                    decoration: const InputDecoration(
                      labelText: '密钥库引用名（可选）',
                      hintText: 'CORP_GIT_TOKEN',
                      isDense: true,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _tokenCtrl,
              obscureText: true,
              decoration: const InputDecoration(
                labelText: '一次性写入访问令牌（留空则沿用密钥库，永不回显）',
                isDense: true,
              ),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: Text(
                    '允许访问内网/私网地址',
                    style: TextStyle(fontSize: 13.5, color: c.textPrimary),
                  ),
                ),
                Switch.adaptive(
                  value: _allowPrivateNet,
                  onChanged: (v) => setState(() => _allowPrivateNet = v),
                ),
              ],
            ),
            if (widget.machines.isNotEmpty) ...[
              const SizedBox(height: 4),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  FilterPill(
                    label: '服务端直连',
                    selected: _fetcherMachineId.isEmpty,
                    onTap: () => setState(() => _fetcherMachineId = ''),
                  ),
                  for (final m in widget.machines)
                    FilterPill(
                      label: '指定 ${m.displayName} 拉取',
                      selected: _fetcherMachineId == m.machineId,
                      onTap: () =>
                          setState(() => _fetcherMachineId = m.machineId),
                    ),
                ],
              ),
            ],
            const SizedBox(height: 16),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                McpSoftActionButton(
                  label: '取消',
                  compact: true,
                  onTap: _saving ? null : () => Navigator.of(context).pop(false),
                ),
                const SizedBox(width: 8),
                McpSoftActionButton(
                  label: '保存',
                  primary: true,
                  compact: true,
                  loading: _saving,
                  onTap: _saving ? null : () => unawaited(_save()),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
