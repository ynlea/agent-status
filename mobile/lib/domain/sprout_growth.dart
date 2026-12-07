import 'models.dart';

/// 轻芽灵动岛每日成长阶段（按当日任务产出自动进阶，次日零点自然重置）。
enum SproutStage {
  /// 休眠种：今日尚无活跃产出
  seed,

  /// 破土芽：刚刚起步
  germinate,

  /// 初生嫩芽：稳定推进中（经典双叶）
  sprout,

  /// 抽枝展叶：高产推进中
  flourish,

  /// 繁芽初绽：今日高光时刻
  bloom;

  int get level => index + 1;

  String get labelZh => switch (this) {
        SproutStage.seed => '休眠种',
        SproutStage.germinate => '破土芽',
        SproutStage.sprout => '初生嫩芽',
        SproutStage.flourish => '抽枝展叶',
        SproutStage.bloom => '繁芽初绽',
      };

  String get shortTag => 'Lv.$level $labelZh';

  String get descriptionZh => switch (this) {
        SproutStage.seed => '今日尚未开工，静待第一轮会话唤醒',
        SproutStage.germinate => '嫩芽刚刚破土，今天的第一批任务已启程',
        SproutStage.sprout => '双叶舒展，编码节奏渐入佳境',
        SproutStage.flourish => '枝叶繁茂，今日多轮协作持续发力',
        SproutStage.bloom => '繁芽初绽，今天是高能输出的一天',
      };

  /// 进阶到下一阶段所需成长分（满级返回 null）。
  int? get nextThreshold => switch (this) {
        SproutStage.seed => 1,
        SproutStage.germinate => 25,
        SproutStage.sprout => 100,
        SproutStage.flourish => 260,
        SproutStage.bloom => null,
      };

  int get minScore => switch (this) {
        SproutStage.seed => 0,
        SproutStage.germinate => 1,
        SproutStage.sprout => 25,
        SproutStage.flourish => 100,
        SproutStage.bloom => 260,
      };

  static SproutStage fromScore(int score) {
    if (score >= 260) return SproutStage.bloom;
    if (score >= 100) return SproutStage.flourish;
    if (score >= 25) return SproutStage.sprout;
    if (score >= 1) return SproutStage.germinate;
    return SproutStage.seed;
  }
}

/// 轻芽实时情绪状态（与多设备会话优先级完全一致）。
enum SproutMood {
  /// 服务未连接
  offline,

  /// 无活跃会话，静置待命
  idle,

  /// 有任务运行中，轻柔舒展发光
  working,

  /// 有会话等待人工确认，轻晃并变色提醒
  confirm,

  /// 有刚完成的会话，清新亮起
  done;

  String get labelZh => switch (this) {
        SproutMood.offline => '离线休眠',
        SproutMood.idle => '静置待命',
        SproutMood.working => '生长吸收中',
        SproutMood.confirm => '待你确认',
        SproutMood.done => '刚完成一轮',
      };

  bool get shouldAnimate =>
      this == SproutMood.working || this == SproutMood.confirm;
}

/// 灵动岛嫩芽当前综合快照（成长阶段 + 实时情绪 + 下一级进度）。
class SproutGrowthState {
  const SproutGrowthState({
    required this.stage,
    required this.mood,
    required this.score,
    required this.stageProgress,
    required this.todayTokens,
    required this.todayEvents,
  });

  final SproutStage stage;
  final SproutMood mood;

  /// 今日综合成长分（由当日 Token 消耗、调用轮次与活跃/完成会话加权计算）。
  final int score;

  /// 当前阶段朝下一阶段的进度（0.0..1.0；满级固定为 1.0）。
  final double stageProgress;

  final int todayTokens;
  final int todayEvents;

  bool get isMaxStage => stage == SproutStage.bloom;

  /// 下一阶段提示文案（用于悬停提示与展开面板副标）。
  String get hintText {
    if (mood == SproutMood.offline) return '连接服务后自动记录今日成长';
    if (mood == SproutMood.confirm) return '有会话等待人工确认，点击查看详情';
    if (isMaxStage) return '${stage.labelZh} · 今日已达满级';
    final next = SproutStage.values[stage.index + 1];
    final pct = (stageProgress * 100).round().clamp(0, 99);
    return '${stage.labelZh} · 距「${next.labelZh}」$pct%';
  }

  /// 根据连接状态、当前会话与今日用量推导嫩芽生长快照。
  factory SproutGrowthState.compute({
    required bool connected,
    required int confirmCount,
    required int workingCount,
    required int doneCount,
    int? todayTokens,
    int todayEvents = 0,
  }) {
    final mood = !connected
        ? SproutMood.offline
        : confirmCount > 0
            ? SproutMood.confirm
            : workingCount > 0
                ? SproutMood.working
                : doneCount > 0
                    ? SproutMood.done
                    : SproutMood.idle;

    final safeTokens = (todayTokens ?? 0) < 0 ? 0 : (todayTokens ?? 0);
    final safeEvents = todayEvents < 0 ? 0 : todayEvents;
    final activeBoost =
        (workingCount > 0 || confirmCount > 0 || doneCount > 0) ? 1 : 0;

    // 成长分规则（次日随当日汇总自然归零）：
    // - 每 200k 真实 Token 记 1 分（52M 即可单独达满级）
    // - 每次有效调用记 1 分（260 次调用亦可满级）
    // - 当日每个已完成根会话额外 +8 分，只要开始工作至少 1 分（破土）
    final tokenPoints = safeTokens ~/ 200000;
    final donePoints = doneCount * 8;
    final rawScore = tokenPoints + safeEvents + donePoints;
    final score =
        rawScore > 0 ? rawScore : ((safeTokens > 0 || activeBoost > 0) ? 1 : 0);

    final stage = SproutStage.fromScore(score);
    final next = stage.nextThreshold;
    final double progress;
    if (next == null) {
      progress = 1.0;
    } else {
      final span = (next - stage.minScore).clamp(1, 1000000);
      progress = ((score - stage.minScore) / span).clamp(0.0, 1.0);
    }

    return SproutGrowthState(
      stage: stage,
      mood: mood,
      score: score,
      stageProgress: progress,
      todayTokens: safeTokens,
      todayEvents: safeEvents,
    );
  }

  /// 为预览页按目标阶段与会话状态构造演示快照。
  factory SproutGrowthState.preview({
    required SproutStage stage,
    required SessionState sessionState,
    bool connected = true,
  }) {
    final mood = !connected
        ? SproutMood.offline
        : switch (sessionState) {
            SessionState.confirm => SproutMood.confirm,
            SessionState.working => SproutMood.working,
            SessionState.done => SproutMood.done,
            SessionState.idle => SproutMood.idle,
          };
    final previewScore = switch (stage) {
      SproutStage.seed => 0,
      SproutStage.germinate => 12,
      SproutStage.sprout => 62,
      SproutStage.flourish => 180,
      SproutStage.bloom => 320,
    };
    final next = stage.nextThreshold;
    final progress = next == null
        ? 1.0
        : ((previewScore - stage.minScore) / (next - stage.minScore))
            .clamp(0.0, 1.0);
    final tokens = switch (stage) {
      SproutStage.seed => 0,
      SproutStage.germinate => 1800000,
      SproutStage.sprout => 11200000,
      SproutStage.flourish => 34500000,
      SproutStage.bloom => 68400000,
    };
    final events = switch (stage) {
      SproutStage.seed => 0,
      SproutStage.germinate => 6,
      SproutStage.sprout => 32,
      SproutStage.flourish => 96,
      SproutStage.bloom => 188,
    };
    return SproutGrowthState(
      stage: stage,
      mood: mood,
      score: previewScore,
      stageProgress: progress,
      todayTokens: tokens,
      todayEvents: events,
    );
  }
}
