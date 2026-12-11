import 'package:animations/animations.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../domain/models.dart';
import 'qingya_motion.dart';

/// 统一同心圆角阶梯（借鉴 oh-my-cpa 秩序：卡片 12px → 控件 8px → 标签/滑块 4px）。
class QingyaRadius {
  static const double xs = 4;
  static const double sm = 8;
  static const double md = 12;
  static const double lg = 16;
  static const double pill = 999;
}

/// 等宽数字样式，用于指标卡、费用与图表刻度对齐。
const kTabularFigures = <FontFeature>[FontFeature.tabularFigures()];

/// 轻量英数与等宽字体族常量。
const kQingyaSansFont = 'Inter';
const kQingyaMonoFont = 'JetBrainsMono';
const kQingyaMonoFallback = <String>[
  'Cascadia Mono',
  'SF Mono',
  'Consolas',
  'monospace',
];

/// 统一等宽文字样式，用于模型名、时间与技术详情字段。
TextStyle qingyaMonoStyle({
  double size = 12,
  FontWeight weight = FontWeight.w500,
  Color? color,
  double? height,
  double? letterSpacing,
  bool tabular = true,
}) {
  return TextStyle(
    fontFamily: kQingyaMonoFont,
    fontFamilyFallback: kQingyaMonoFallback,
    fontSize: size,
    fontWeight: weight,
    color: color,
    height: height,
    letterSpacing: letterSpacing,
    fontFeatures: tabular ? kTabularFigures : null,
    decoration: TextDecoration.none,
  );
}

/// 现代通透视觉色板（深浅双主题同等精修：克制中性底色 + 柔和低饱和状态色 + 毛玻璃层次）。
@immutable
class QingyaPalette extends ThemeExtension<QingyaPalette> {
  const QingyaPalette({
    required this.brightness,
    required this.canvas,
    required this.scaffold,
    required this.card,
    required this.cardElevated,
    required this.surfaceSubtle,
    required this.surfaceHover,
    required this.glass,
    required this.glassSubtle,
    required this.glassBorder,
    required this.hairline,
    required this.primary,
    required this.primaryDark,
    required this.primarySoft,
    required this.device,
    required this.deviceSoft,
    required this.textPrimary,
    required this.textSecondary,
    required this.textTertiary,
    required this.confirm,
    required this.confirmSoft,
    required this.working,
    required this.workingSoft,
    required this.done,
    required this.doneSoft,
    required this.idle,
    required this.idleSoft,
    required this.online,
    required this.offline,
    required this.divider,
    required this.navInactive,
    required this.shadow,
    required this.shadowStrong,
    required this.border,
    required this.switchTrackOff,
    required this.bubbleFill,
    required this.agentClaude,
    required this.agentClaudeSoft,
    required this.agentCodex,
    required this.agentCodexSoft,
    required this.agentOpencode,
    required this.agentOpencodeSoft,
    required this.agentPi,
    required this.agentPiSoft,
    required this.chartRose,
  });

  final Brightness brightness;
  /// 侧栏“书桌”底色，退后内容区一档形成空间层次。
  final Color canvas;
  final Color scaffold;
  final Color card;
  final Color cardElevated;
  final Color surfaceSubtle;
  final Color surfaceHover;
  final Color glass;
  final Color glassSubtle;
  final Color glassBorder;
  final Color hairline;
  final Color primary;
  final Color primaryDark;
  final Color primarySoft;
  final Color device;
  final Color deviceSoft;
  final Color textPrimary;
  final Color textSecondary;
  final Color textTertiary;
  final Color confirm;
  final Color confirmSoft;
  final Color working;
  final Color workingSoft;
  final Color done;
  final Color doneSoft;
  final Color idle;
  final Color idleSoft;
  final Color online;
  final Color offline;
  final Color divider;
  final Color navInactive;
  final Color shadow;
  final Color shadowStrong;
  final Color border;
  final Color switchTrackOff;
  final Color bubbleFill;
  final Color agentClaude;
  final Color agentClaudeSoft;
  final Color agentCodex;
  final Color agentCodexSoft;
  final Color agentOpencode;
  final Color agentOpencodeSoft;
  final Color agentPi;
  final Color agentPiSoft;
  final Color chartRose;

  bool get isDark => brightness == Brightness.dark;

  /// 卡片深浅分治阴影：浅色极淡双层接触影，深色克制收底配合顶部 1px 受光高光线。
  List<BoxShadow> get cardShadow => isDark
      ? const [
          BoxShadow(
            color: Color(0x33000000),
            blurRadius: 8,
            spreadRadius: -2,
            offset: Offset(0, 2),
          ),
        ]
      : const [
          BoxShadow(
            color: Color(0x070E0E0F),
            blurRadius: 2,
            offset: Offset(0, 1),
          ),
          BoxShadow(
            color: Color(0x0A0E0E0F),
            blurRadius: 10,
            spreadRadius: -4,
            offset: Offset(0, 4),
          ),
        ];

  /// 选中/抬起态投影（用轻抬起替代彩色粗外框）。
  List<BoxShadow> get selectedShadow => isDark
      ? const [
          BoxShadow(
            color: Color(0x52000000),
            blurRadius: 14,
            spreadRadius: -4,
            offset: Offset(0, 4),
          ),
        ]
      : const [
          BoxShadow(
            color: Color(0x0D0E0E0F),
            blurRadius: 3,
            offset: Offset(0, 1),
          ),
          BoxShadow(
            color: Color(0x140E0E0F),
            blurRadius: 14,
            spreadRadius: -6,
            offset: Offset(0, 6),
          ),
        ];

  /// 深色模式卡片顶部 1px 极淡受光高光线。
  Color get topHighlight =>
      isDark ? Colors.white.withValues(alpha: 0.055) : Colors.transparent;

  /// 桌面悬停时深色模式微提亮的顶部 1px 受光高光线。
  Color get topHighlightHover =>
      isDark ? Colors.white.withValues(alpha: 0.13) : Colors.transparent;

  /// 卡片悬停态发丝边微提亮。
  Color get cardHoverBorder => isDark
      ? Color.lerp(hairline, Colors.white, 0.14)!
      : Color.lerp(hairline, textPrimary, 0.14)!;

  /// 卡片悬停态轻抬接触阴影（浅色模式柔和抬起，深色模式微加深收底）。
  List<BoxShadow> get cardHoverShadow => isDark
      ? const [
          BoxShadow(
            color: Color(0x4A000000),
            blurRadius: 14,
            spreadRadius: -2,
            offset: Offset(0, 4),
          ),
        ]
      : const [
          BoxShadow(
            color: Color(0x0B0E0E0F),
            blurRadius: 4,
            offset: Offset(0, 2),
          ),
          BoxShadow(
            color: Color(0x130E0E0F),
            blurRadius: 16,
            spreadRadius: -4,
            offset: Offset(0, 7),
          ),
        ];

  /// 选中态微提亮底色与抬起边线。
  Color get selectSurface => cardElevated;
  Color get selectBorder => isDark
      ? Colors.white.withValues(alpha: 0.22)
      : textPrimary.withValues(alpha: 0.22);

  /// 去红化缓存效率连续色阶（0% 暖黄 → 100% 柔绿，低命中不标红）。
  Color cacheRateColor(double? rate) {
    if (rate == null) return textTertiary;
    final t = rate.clamp(0.0, 1.0);
    return Color.lerp(working, done, t)!;
  }

  /// 去红化耗时连续色阶（短耗时柔绿 → 长耗时暖橙，慢不等于错）。
  Color durationColor(int seconds) {
    if (seconds <= 0) return textTertiary;
    final t = (seconds / 3600.0).clamp(0.0, 1.0);
    return Color.lerp(done, working, t)!;
  }

  /// 首字延时三档表现色（编码代理长上下文口径）：
  /// `< 5s` 绿、`5s–10s` 黄、`≥ 10s` 红；无数据时保持弱灰。
  Color ttftColor(int? ms) {
    if (ms == null || ms <= 0) return textTertiary;
    if (ms < 5000) return done;
    if (ms < 10000) return working;
    return confirm;
  }

  /// 生成速度三档表现色（编码模型流速口径）：
  /// `≥ 50 tok/s` 绿、`20–50 tok/s` 黄、`< 20 tok/s` 红；无数据时保持弱灰。
  Color tpsColor(double? tps) {
    if (tps == null || tps <= 0) return textTertiary;
    if (tps >= 50) return done;
    if (tps >= 20) return working;
    return confirm;
  }

  /// 降饱和环比涨跌色（克制易读，不做刺眼红绿灯）。
  Color get trendUp => Color.lerp(textSecondary, confirm, 0.64)!;
  Color get trendDown => Color.lerp(textSecondary, done, 0.64)!;

  /// 热力图三态色阶：未采集 / 已采集为 0 / 有量平方根映射。
  Color get heatmapUnrecorded =>
      isDark ? Color.lerp(card, Colors.white, 0.04)! : surfaceSubtle;
  Color get heatmapZero => isDark
      ? Color.lerp(card, Colors.white, 0.095)!
      : Color.lerp(surfaceSubtle, border, 0.55)!;

  Color heatmapValueColor(double sqrtRatio) {
    final t = sqrtRatio.clamp(0.0, 1.0);
    return Color.lerp(heatmapZero, primary, 0.24 + 0.76 * t)!;
  }

  /// 轻芽活跃日历五阶生长色板（随三套主题预设与深浅模式自然联动）。
  Color get sproutDormant => isDark
      ? Color.lerp(card, textTertiary, 0.36)!
      : Color.lerp(surfaceSubtle, border, 0.74)!;

  Color get sproutGerminate => isDark
      ? Color.lerp(card, done, 0.44)!
      : Color.lerp(card, done, 0.42)!;

  Color get sproutLeaf => isDark
      ? Color.lerp(card, done, 0.74)!
      : Color.lerp(card, done, 0.72)!;

  Color get sproutTwinLeft => done;

  Color get sproutTwinRight => isDark
      ? Color.lerp(done, const Color(0xFF6EF5BA), 0.38)!
      : Color.lerp(done, const Color(0xFF0A6648), 0.22)!;

  Color get sproutStem => isDark
      ? Color.lerp(card, done, 0.62)!
      : Color.lerp(done, const Color(0xFF0F6B4E), 0.18)!;

  Color get sproutBloomPetal =>
      isDark ? const Color(0xFFFCD34D) : const Color(0xFFE08A0B);

  Color get sproutBloomCore =>
      isDark ? const Color(0xFFFFFBEB) : const Color(0xFFFFF7D6);

  Color get sproutStreakBg => done.withValues(alpha: isDark ? 0.14 : 0.10);

  Color get sproutStreakFg => isDark ? sproutTwinRight : done;

  /// 工作节律昼夜四时段光色（月光 00–05 / 晨露 06–11 / 晴午 12–17 / 暮色 18–23）。
  Color get circadianNight => agentPi;
  Color get circadianMorning => done;
  Color get circadianNoon => working;
  Color get circadianEvening =>
      isDark ? const Color(0xFF38BDF8) : agentOpencode;

  Color get circadianTrack => isDark
      ? Colors.white.withValues(alpha: 0.055)
      : textPrimary.withValues(alpha: 0.065);

  /// 悬浮导航胶囊与抽屉浮层阴影。
  List<BoxShadow> get floatingShadow => isDark
      ? [
          BoxShadow(
            color: shadowStrong,
            blurRadius: 28,
            offset: const Offset(0, 10),
          ),
        ]
      : [
          BoxShadow(
            color: shadowStrong,
            blurRadius: 30,
            spreadRadius: -4,
            offset: const Offset(0, 12),
          ),
          BoxShadow(
            color: shadow,
            blurRadius: 8,
            offset: const Offset(0, 2),
          ),
        ];

  /// 图表多系列低饱和和谐色板。
  List<Color> get chartSeries => [
        primary,
        agentCodex,
        agentOpencode,
        agentPi,
        working,
        chartRose,
      ];

  Color stateColor(SessionState s) => switch (s) {
        SessionState.confirm => confirm,
        SessionState.working => working,
        SessionState.done => done,
        SessionState.idle => idle,
      };

  Color stateSoft(SessionState s) => switch (s) {
        SessionState.confirm => confirmSoft,
        SessionState.working => workingSoft,
        SessionState.done => doneSoft,
        SessionState.idle => idleSoft,
      };

  Color agentColor(String agent) {
    final key = agent.toLowerCase().trim();
    switch (key) {
      case 'claude':
      case 'cline':
      case 'roo':
        return agentClaude;
      case 'codex':
      case 'copilot':
      case 'amp':
        return agentCodex;
      case 'opencode':
      case 'kilo':
      case 'zed':
        return agentOpencode;
      case 'antigravity':
      case 'gemini':
        return primary;
      case 'pi':
      case 'omp':
      case 'omo':
        return agentPi;
      case 'dsh':
      case 'qwen':
      case 'kimi':
        return isDark ? const Color(0xFF56B4DC) : const Color(0xFF2B7FA8);
      case 'hermes':
      case 'openclaw':
      case 'goose':
        return working;
      case 'grok':
      case 'droid':
      case 'kiro':
      case 'zcode':
      case 'codebuddy':
      case 'workbuddy':
        return chartRose;
      case '':
      case 'unknown':
        return textTertiary;
      default:
        final h = key.codeUnits.fold<int>(0, (acc, v) => acc * 31 + v);
        return chartSeries[h.abs() % chartSeries.length];
    }
  }

  Color agentSoft(String agent) {
    final key = agent.toLowerCase().trim();
    if (key.isEmpty || key == 'unknown') return surfaceSubtle;
    return agentColor(key).withValues(alpha: isDark ? 0.16 : 0.10);
  }

  static const light = QingyaPalette(
    brightness: Brightness.light,
    canvas: Color(0xFFEDEDEE),
    scaffold: Color(0xFFF7F7F8),
    card: Color(0xFFFFFFFF),
    cardElevated: Color(0xFFFEFEFE),
    surfaceSubtle: Color(0xFFF0F0F2),
    surfaceHover: Color(0xFFE7E7EA),
    glass: Color(0xDEFFFFFF),
    glassSubtle: Color(0xDCF7F7F8),
    glassBorder: Color(0xD6FFFFFF),
    hairline: Color(0xFFE2E2E6),
    primary: Color(0xFF1C6BA3),
    primaryDark: Color(0xFF145482),
    primarySoft: Color(0x161C6BA3),
    device: Color(0xFF1C6BA3),
    deviceSoft: Color(0x161C6BA3),
    textPrimary: Color(0xFF1E1E20),
    textSecondary: Color(0xFF525255),
    textTertiary: Color(0xFF78787C),
    confirm: Color(0xFFD64550),
    confirmSoft: Color(0x16D64550),
    working: Color(0xFFC47A1E),
    workingSoft: Color(0x18C47A1E),
    done: Color(0xFF159A6E),
    doneSoft: Color(0x16159A6E),
    idle: Color(0xFF78787C),
    idleSoft: Color(0xFFF0F0F2),
    online: Color(0xFF159A6E),
    offline: Color(0xFF9B9B9E),
    divider: Color(0xFFECECEF),
    navInactive: Color(0xFF78787C),
    shadow: Color(0x0B0E0E0F),
    shadowStrong: Color(0x180E0E0F),
    border: Color(0xFFD6D6DA),
    switchTrackOff: Color(0xFFD2D2D6),
    bubbleFill: Color(0xFFFFFFFF),
    agentClaude: Color(0xFFC96F4E),
    agentClaudeSoft: Color(0x18C96F4E),
    agentCodex: Color(0xFF159A6E),
    agentCodexSoft: Color(0x18159A6E),
    agentOpencode: Color(0xFF1C6BA3),
    agentOpencodeSoft: Color(0x181C6BA3),
    agentPi: Color(0xFF7A63D6),
    agentPiSoft: Color(0x187A63D6),
    chartRose: Color(0xFFC95A85),
  );

  static const dark = QingyaPalette(
    brightness: Brightness.dark,
    canvas: Color(0xFF09090A),
    scaffold: Color(0xFF131314),
    card: Color(0xFF19191B),
    cardElevated: Color(0xFF212123),
    surfaceSubtle: Color(0xFF232326),
    surfaceHover: Color(0xFF2B2B2F),
    glass: Color(0xD419191B),
    glassSubtle: Color(0xD0131314),
    glassBorder: Color(0x22FFFFFF),
    hairline: Color(0xFF2B2B2E),
    primary: Color(0xFF00A2FB),
    primaryDark: Color(0xFF4CBDFD),
    primarySoft: Color(0x2200A2FB),
    device: Color(0xFF00A2FB),
    deviceSoft: Color(0x2200A2FB),
    textPrimary: Color(0xFFE3E3E4),
    textSecondary: Color(0xFFA7A7AB),
    textTertiary: Color(0xFF7B7B7F),
    confirm: Color(0xFFEF5F6B),
    confirmSoft: Color(0x24EF5F6B),
    working: Color(0xFFE8A23C),
    workingSoft: Color(0x24E8A23C),
    done: Color(0xFF22BE8A),
    doneSoft: Color(0x2222BE8A),
    idle: Color(0xFF7B7B7F),
    idleSoft: Color(0xFF222225),
    online: Color(0xFF22BE8A),
    offline: Color(0xFF56565A),
    divider: Color(0xFF222225),
    navInactive: Color(0xFF7B7B7F),
    shadow: Color(0x2E000000),
    shadowStrong: Color(0x5A000000),
    border: Color(0xFF36363A),
    switchTrackOff: Color(0xFF36363A),
    bubbleFill: Color(0xFF212123),
    agentClaude: Color(0xFFDC886A),
    agentClaudeSoft: Color(0x24DC886A),
    agentCodex: Color(0xFF22BE8A),
    agentCodexSoft: Color(0x2422BE8A),
    agentOpencode: Color(0xFF4CA8E0),
    agentOpencodeSoft: Color(0x244CA8E0),
    agentPi: Color(0xFF9D89EA),
    agentPiSoft: Color(0x249D89EA),
    chartRose: Color(0xFFDC7AA2),
  );

  static const lightSlate = QingyaPalette(
    brightness: Brightness.light,
    canvas: Color(0xFFE6ECF3),
    scaffold: Color(0xFFF4F7FA),
    card: Color(0xFFFFFFFF),
    cardElevated: Color(0xFFFCFDFF),
    surfaceSubtle: Color(0xFFEBF0F5),
    surfaceHover: Color(0xFFE0E8F0),
    glass: Color(0xDEFFFFFF),
    glassSubtle: Color(0xDCF4F7FA),
    glassBorder: Color(0xD6FFFFFF),
    hairline: Color(0xFFD6DFE8),
    primary: Color(0xFF245399),
    primaryDark: Color(0xFF1A3F78),
    primarySoft: Color(0x16245399),
    device: Color(0xFF245399),
    deviceSoft: Color(0x16245399),
    textPrimary: Color(0xFF192028),
    textSecondary: Color(0xFF47505A),
    textTertiary: Color(0xFF6A7480),
    confirm: Color(0xFFD64550),
    confirmSoft: Color(0x16D64550),
    working: Color(0xFFC47A1E),
    workingSoft: Color(0x18C47A1E),
    done: Color(0xFF159A6E),
    doneSoft: Color(0x16159A6E),
    idle: Color(0xFF6A7480),
    idleSoft: Color(0xFFEBF0F5),
    online: Color(0xFF159A6E),
    offline: Color(0xFF88929E),
    divider: Color(0xFFE5ECF3),
    navInactive: Color(0xFF6A7480),
    shadow: Color(0x0B0F172A),
    shadowStrong: Color(0x180F172A),
    border: Color(0xFFC7D3DF),
    switchTrackOff: Color(0xFFCAD4E0),
    bubbleFill: Color(0xFFFFFFFF),
    agentClaude: Color(0xFFC96F4E),
    agentClaudeSoft: Color(0x18C96F4E),
    agentCodex: Color(0xFF159A6E),
    agentCodexSoft: Color(0x18159A6E),
    agentOpencode: Color(0xFF245399),
    agentOpencodeSoft: Color(0x18245399),
    agentPi: Color(0xFF7A63D6),
    agentPiSoft: Color(0x187A63D6),
    chartRose: Color(0xFFC95A85),
  );

  static const darkSlate = QingyaPalette(
    brightness: Brightness.dark,
    canvas: Color(0xFF13171C),
    scaffold: Color(0xFF1C2127),
    card: Color(0xFF222830),
    cardElevated: Color(0xFF2B323B),
    surfaceSubtle: Color(0xFF29303A),
    surfaceHover: Color(0xFF323B47),
    glass: Color(0xD4222830),
    glassSubtle: Color(0xD01C2127),
    glassBorder: Color(0x22FFFFFF),
    hairline: Color(0xFF363D49),
    primary: Color(0xFF6EA3F0),
    primaryDark: Color(0xFF93BBF5),
    primarySoft: Color(0x246EA3F0),
    device: Color(0xFF6EA3F0),
    deviceSoft: Color(0x246EA3F0),
    textPrimary: Color(0xFFE8ECF2),
    textSecondary: Color(0xFFB8C0CC),
    textTertiary: Color(0xFF8992A0),
    confirm: Color(0xFFEF6B76),
    confirmSoft: Color(0x24EF6B76),
    working: Color(0xFFE8A23C),
    workingSoft: Color(0x24E8A23C),
    done: Color(0xFF36C291),
    doneSoft: Color(0x2236C291),
    idle: Color(0xFF8992A0),
    idleSoft: Color(0xFF29303A),
    online: Color(0xFF36C291),
    offline: Color(0xFF666F7D),
    divider: Color(0xFF2C333F),
    navInactive: Color(0xFF8992A0),
    shadow: Color(0x2E000000),
    shadowStrong: Color(0x5A000000),
    border: Color(0xFF424B5A),
    switchTrackOff: Color(0xFF3B4350),
    bubbleFill: Color(0xFF2B323B),
    agentClaude: Color(0xFFDC886A),
    agentClaudeSoft: Color(0x24DC886A),
    agentCodex: Color(0xFF36C291),
    agentCodexSoft: Color(0x2436C291),
    agentOpencode: Color(0xFF6EA3F0),
    agentOpencodeSoft: Color(0x246EA3F0),
    agentPi: Color(0xFF9D89EA),
    agentPiSoft: Color(0x249D89EA),
    chartRose: Color(0xFFDC7AA2),
  );

  static const lightWarm = QingyaPalette(
    brightness: Brightness.light,
    canvas: Color(0xFFEAE2D1),
    scaffold: Color(0xFFF8F3E8),
    card: Color(0xFFFFFCF5),
    cardElevated: Color(0xFFFFFDF9),
    surfaceSubtle: Color(0xFFEFE8D8),
    surfaceHover: Color(0xFFE5DCC8),
    glass: Color(0xDEFFFCF5),
    glassSubtle: Color(0xDCF8F3E8),
    glassBorder: Color(0xD6FFFCF5),
    hairline: Color(0xFFDED3C0),
    primary: Color(0xFF0F6D66),
    primaryDark: Color(0xFF0A524D),
    primarySoft: Color(0x160F6D66),
    device: Color(0xFF0F6D66),
    deviceSoft: Color(0x160F6D66),
    textPrimary: Color(0xFF2F2A22),
    textSecondary: Color(0xFF5F574B),
    textTertiary: Color(0xFF786E5F),
    confirm: Color(0xFFC9444B),
    confirmSoft: Color(0x16C9444B),
    working: Color(0xFFB8741E),
    workingSoft: Color(0x18B8741E),
    done: Color(0xFF198762),
    doneSoft: Color(0x16198762),
    idle: Color(0xFF786E5F),
    idleSoft: Color(0xFFEFE8D8),
    online: Color(0xFF198762),
    offline: Color(0xFF9B8F7D),
    divider: Color(0xFFE9E0CE),
    navInactive: Color(0xFF786E5F),
    shadow: Color(0x0B2F2A22),
    shadowStrong: Color(0x182F2A22),
    border: Color(0xFFCFC2AC),
    switchTrackOff: Color(0xFFD4C9B5),
    bubbleFill: Color(0xFFFFFCF5),
    agentClaude: Color(0xFFC46848),
    agentClaudeSoft: Color(0x18C46848),
    agentCodex: Color(0xFF198762),
    agentCodexSoft: Color(0x18198762),
    agentOpencode: Color(0xFF0F6D66),
    agentOpencodeSoft: Color(0x180F6D66),
    agentPi: Color(0xFF7A63D6),
    agentPiSoft: Color(0x187A63D6),
    chartRose: Color(0xFFB8547B),
  );

  static const darkWarm = QingyaPalette(
    brightness: Brightness.dark,
    canvas: Color(0xFF080C0A),
    scaffold: Color(0xFF0E1411),
    card: Color(0xFF141D17),
    cardElevated: Color(0xFF1D2A21),
    surfaceSubtle: Color(0xFF19241D),
    surfaceHover: Color(0xFF223128),
    glass: Color(0xD4141D17),
    glassSubtle: Color(0xD00E1411),
    glassBorder: Color(0x22FFFFFF),
    hairline: Color(0xFF293A2F),
    primary: Color(0xFF7BD4A4),
    primaryDark: Color(0xFF9EE2BD),
    primarySoft: Color(0x227BD4A4),
    device: Color(0xFF7BD4A4),
    deviceSoft: Color(0x227BD4A4),
    textPrimary: Color(0xFFEDF5EF),
    textSecondary: Color(0xFFA8B8AD),
    textTertiary: Color(0xFF74887B),
    confirm: Color(0xFFEF6B76),
    confirmSoft: Color(0x24EF6B76),
    working: Color(0xFFE5A140),
    workingSoft: Color(0x24E5A140),
    done: Color(0xFF56C994),
    doneSoft: Color(0x2256C994),
    idle: Color(0xFF74887B),
    idleSoft: Color(0xFF19241D),
    online: Color(0xFF56C994),
    offline: Color(0xFF526558),
    divider: Color(0xFF1E2C23),
    navInactive: Color(0xFF74887B),
    shadow: Color(0x2E000000),
    shadowStrong: Color(0x5A000000),
    border: Color(0xFF34493C),
    switchTrackOff: Color(0xFF2F4236),
    bubbleFill: Color(0xFF1D2A21),
    agentClaude: Color(0xFFDC886A),
    agentClaudeSoft: Color(0x24DC886A),
    agentCodex: Color(0xFF56C994),
    agentCodexSoft: Color(0x2456C994),
    agentOpencode: Color(0xFF5FB5C9),
    agentOpencodeSoft: Color(0x245FB5C9),
    agentPi: Color(0xFF9D89EA),
    agentPiSoft: Color(0x249D89EA),
    chartRose: Color(0xFFDC7AA2),
  );

  static QingyaPalette resolve(Brightness brightness, AppColorPreset preset) {
    final darkMode = brightness == Brightness.dark;
    return switch (preset) {
      AppColorPreset.neutral => darkMode ? dark : light,
      AppColorPreset.slate => darkMode ? darkSlate : lightSlate,
      AppColorPreset.warm => darkMode ? darkWarm : lightWarm,
    };
  }

  @override
  QingyaPalette copyWith({
    Brightness? brightness,
    Color? canvas,
    Color? scaffold,
    Color? card,
    Color? cardElevated,
    Color? surfaceSubtle,
    Color? surfaceHover,
    Color? glass,
    Color? glassSubtle,
    Color? glassBorder,
    Color? hairline,
    Color? primary,
    Color? primaryDark,
    Color? primarySoft,
    Color? device,
    Color? deviceSoft,
    Color? textPrimary,
    Color? textSecondary,
    Color? textTertiary,
    Color? confirm,
    Color? confirmSoft,
    Color? working,
    Color? workingSoft,
    Color? done,
    Color? doneSoft,
    Color? idle,
    Color? idleSoft,
    Color? online,
    Color? offline,
    Color? divider,
    Color? navInactive,
    Color? shadow,
    Color? shadowStrong,
    Color? border,
    Color? switchTrackOff,
    Color? bubbleFill,
    Color? agentClaude,
    Color? agentClaudeSoft,
    Color? agentCodex,
    Color? agentCodexSoft,
    Color? agentOpencode,
    Color? agentOpencodeSoft,
    Color? agentPi,
    Color? agentPiSoft,
    Color? chartRose,
  }) {
    return QingyaPalette(
      brightness: brightness ?? this.brightness,
      canvas: canvas ?? this.canvas,
      scaffold: scaffold ?? this.scaffold,
      card: card ?? this.card,
      cardElevated: cardElevated ?? this.cardElevated,
      surfaceSubtle: surfaceSubtle ?? this.surfaceSubtle,
      surfaceHover: surfaceHover ?? this.surfaceHover,
      glass: glass ?? this.glass,
      glassSubtle: glassSubtle ?? this.glassSubtle,
      glassBorder: glassBorder ?? this.glassBorder,
      hairline: hairline ?? this.hairline,
      primary: primary ?? this.primary,
      primaryDark: primaryDark ?? this.primaryDark,
      primarySoft: primarySoft ?? this.primarySoft,
      device: device ?? this.device,
      deviceSoft: deviceSoft ?? this.deviceSoft,
      textPrimary: textPrimary ?? this.textPrimary,
      textSecondary: textSecondary ?? this.textSecondary,
      textTertiary: textTertiary ?? this.textTertiary,
      confirm: confirm ?? this.confirm,
      confirmSoft: confirmSoft ?? this.confirmSoft,
      working: working ?? this.working,
      workingSoft: workingSoft ?? this.workingSoft,
      done: done ?? this.done,
      doneSoft: doneSoft ?? this.doneSoft,
      idle: idle ?? this.idle,
      idleSoft: idleSoft ?? this.idleSoft,
      online: online ?? this.online,
      offline: offline ?? this.offline,
      divider: divider ?? this.divider,
      navInactive: navInactive ?? this.navInactive,
      shadow: shadow ?? this.shadow,
      shadowStrong: shadowStrong ?? this.shadowStrong,
      border: border ?? this.border,
      switchTrackOff: switchTrackOff ?? this.switchTrackOff,
      bubbleFill: bubbleFill ?? this.bubbleFill,
      agentClaude: agentClaude ?? this.agentClaude,
      agentClaudeSoft: agentClaudeSoft ?? this.agentClaudeSoft,
      agentCodex: agentCodex ?? this.agentCodex,
      agentCodexSoft: agentCodexSoft ?? this.agentCodexSoft,
      agentOpencode: agentOpencode ?? this.agentOpencode,
      agentOpencodeSoft: agentOpencodeSoft ?? this.agentOpencodeSoft,
      agentPi: agentPi ?? this.agentPi,
      agentPiSoft: agentPiSoft ?? this.agentPiSoft,
      chartRose: chartRose ?? this.chartRose,
    );
  }

  @override
  QingyaPalette lerp(ThemeExtension<QingyaPalette>? other, double t) {
    if (other is! QingyaPalette) return this;
    Color mix(Color a, Color b) => Color.lerp(a, b, t)!;
    return QingyaPalette(
      brightness: t < 0.5 ? brightness : other.brightness,
      canvas: mix(canvas, other.canvas),
      scaffold: mix(scaffold, other.scaffold),
      card: mix(card, other.card),
      cardElevated: mix(cardElevated, other.cardElevated),
      surfaceSubtle: mix(surfaceSubtle, other.surfaceSubtle),
      surfaceHover: mix(surfaceHover, other.surfaceHover),
      glass: mix(glass, other.glass),
      glassSubtle: mix(glassSubtle, other.glassSubtle),
      glassBorder: mix(glassBorder, other.glassBorder),
      hairline: mix(hairline, other.hairline),
      primary: mix(primary, other.primary),
      primaryDark: mix(primaryDark, other.primaryDark),
      primarySoft: mix(primarySoft, other.primarySoft),
      device: mix(device, other.device),
      deviceSoft: mix(deviceSoft, other.deviceSoft),
      textPrimary: mix(textPrimary, other.textPrimary),
      textSecondary: mix(textSecondary, other.textSecondary),
      textTertiary: mix(textTertiary, other.textTertiary),
      confirm: mix(confirm, other.confirm),
      confirmSoft: mix(confirmSoft, other.confirmSoft),
      working: mix(working, other.working),
      workingSoft: mix(workingSoft, other.workingSoft),
      done: mix(done, other.done),
      doneSoft: mix(doneSoft, other.doneSoft),
      idle: mix(idle, other.idle),
      idleSoft: mix(idleSoft, other.idleSoft),
      online: mix(online, other.online),
      offline: mix(offline, other.offline),
      divider: mix(divider, other.divider),
      navInactive: mix(navInactive, other.navInactive),
      shadow: mix(shadow, other.shadow),
      shadowStrong: mix(shadowStrong, other.shadowStrong),
      border: mix(border, other.border),
      switchTrackOff: mix(switchTrackOff, other.switchTrackOff),
      bubbleFill: mix(bubbleFill, other.bubbleFill),
      agentClaude: mix(agentClaude, other.agentClaude),
      agentClaudeSoft: mix(agentClaudeSoft, other.agentClaudeSoft),
      agentCodex: mix(agentCodex, other.agentCodex),
      agentCodexSoft: mix(agentCodexSoft, other.agentCodexSoft),
      agentOpencode: mix(agentOpencode, other.agentOpencode),
      agentOpencodeSoft: mix(agentOpencodeSoft, other.agentOpencodeSoft),
      agentPi: mix(agentPi, other.agentPi),
      agentPiSoft: mix(agentPiSoft, other.agentPiSoft),
      chartRose: mix(chartRose, other.chartRose),
    );
  }
}

extension QingyaThemeContext on BuildContext {
  QingyaPalette get qingya =>
      Theme.of(this).extension<QingyaPalette>() ?? QingyaPalette.light;
}

class QingyaTheme {
  static final Map<(Brightness, AppColorPreset, TargetPlatform), ThemeData>
      _cache = <(Brightness, AppColorPreset, TargetPlatform), ThemeData>{};

  static ThemeData light({AppColorPreset preset = AppColorPreset.neutral}) =>
      _cache.putIfAbsent(
        (Brightness.light, preset, defaultTargetPlatform),
        () => _build(
          Brightness.light,
          QingyaPalette.resolve(Brightness.light, preset),
        ),
      );

  static ThemeData dark({AppColorPreset preset = AppColorPreset.neutral}) =>
      _cache.putIfAbsent(
        (Brightness.dark, preset, defaultTargetPlatform),
        () => _build(
          Brightness.dark,
          QingyaPalette.resolve(Brightness.dark, preset),
        ),
      );

  static ThemeData _build(Brightness brightness, QingyaPalette p) {
    final isWin = !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;
    final fallback = isWin
        ? const <String>[
            'Microsoft YaHei UI',
            'Microsoft YaHei',
            'Segoe UI',
            'PingFang SC',
            'Noto Sans CJK SC',
          ]
        : const <String>[
            'PingFang SC',
            'HarmonyOS Sans SC',
            'Noto Sans CJK SC',
            'Noto Sans SC',
            'Roboto',
          ];

    TextStyle text(
      double size, {
      FontWeight weight = FontWeight.w400,
      Color? color,
      double height = 1.4,
      double? letterSpacing,
      bool tabular = false,
    }) {
      return TextStyle(
        fontFamily: kQingyaSansFont,
        fontFamilyFallback: fallback,
        fontSize: size,
        fontWeight: weight,
        color: color ?? p.textPrimary,
        height: height,
        letterSpacing: letterSpacing,
        fontFeatures: tabular ? kTabularFigures : null,
        decoration: TextDecoration.none,
      );
    }

    final textTheme = TextTheme(
      displayLarge: text(
        28,
        weight: FontWeight.w700,
        height: 1.15,
        letterSpacing: -0.6,
        tabular: true,
      ),
      displayMedium: text(
        24,
        weight: FontWeight.w700,
        height: 1.18,
        letterSpacing: -0.5,
        tabular: true,
      ),
      displaySmall: text(21, weight: FontWeight.w600, height: 1.25),
      headlineLarge: text(21, weight: FontWeight.w600, height: 1.25),
      headlineMedium: text(19, weight: FontWeight.w600, height: 1.25),
      headlineSmall: text(17, weight: FontWeight.w600, height: 1.3),
      titleLarge: text(15.5, weight: FontWeight.w600, height: 1.3),
      titleMedium: text(14.5, weight: FontWeight.w600, height: 1.35),
      titleSmall: text(13, weight: FontWeight.w600, height: 1.35),
      bodyLarge: text(14.5, height: 1.48),
      bodyMedium: text(13.5, height: 1.45),
      bodySmall: text(12, color: p.textSecondary, height: 1.38),
      labelLarge: text(13, weight: FontWeight.w600, height: 1.25),
      labelMedium: text(12, weight: FontWeight.w500, height: 1.25),
      labelSmall: text(11, weight: FontWeight.w500, height: 1.25),
    );

    final base = ThemeData(
      useMaterial3: true,
      brightness: brightness,
      colorScheme: ColorScheme(
        brightness: brightness,
        primary: p.primary,
        onPrimary: Colors.white,
        secondary: p.agentCodex,
        onSecondary: Colors.white,
        surface: p.card,
        onSurface: p.textPrimary,
        error: p.confirm,
        onError: Colors.white,
      ),
      scaffoldBackgroundColor: p.scaffold,
      fontFamily: kQingyaSansFont,
      fontFamilyFallback: fallback,
      textTheme: textTheme,
      primaryTextTheme: textTheme,
      visualDensity: VisualDensity.standard,
      materialTapTargetSize: MaterialTapTargetSize.padded,
      extensions: [p],
    );

    return base.copyWith(
      pageTransitionsTheme: const PageTransitionsTheme(
        builders: {
          TargetPlatform.android: _QingyaPageTransitionsBuilder(),
          TargetPlatform.iOS: _QingyaPageTransitionsBuilder(),
          TargetPlatform.macOS: _QingyaPageTransitionsBuilder(),
          TargetPlatform.linux: _QingyaPageTransitionsBuilder(),
          TargetPlatform.windows: _QingyaPageTransitionsBuilder(),
        },
      ),
      appBarTheme: AppBarTheme(
        backgroundColor: Colors.transparent,
        foregroundColor: p.textPrimary,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
        titleTextStyle: text(18, weight: FontWeight.w600, height: 1.2),
      ),
      iconTheme: IconThemeData(color: p.textPrimary, size: 20),
      primaryIconTheme: IconThemeData(color: p.primary, size: 20),
      dividerColor: p.divider,
      dividerTheme: DividerThemeData(color: p.divider, thickness: 1, space: 1),
      splashColor: p.textPrimary.withValues(alpha: 0.05),
      highlightColor: p.textPrimary.withValues(alpha: 0.03),
      hoverColor: p.textPrimary.withValues(alpha: 0.035),
      scrollbarTheme: ScrollbarThemeData(
        radius: const Radius.circular(QingyaRadius.pill),
        thickness: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.hovered) ||
              states.contains(WidgetState.dragged)) {
            return 7.0;
          }
          return 5.0;
        }),
        thumbColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.dragged)) {
            return p.textTertiary.withValues(alpha: p.isDark ? 0.62 : 0.56);
          }
          if (states.contains(WidgetState.hovered)) {
            return p.textTertiary.withValues(alpha: p.isDark ? 0.46 : 0.40);
          }
          return p.textTertiary.withValues(alpha: p.isDark ? 0.28 : 0.24);
        }),
        trackColor: const WidgetStatePropertyAll(Colors.transparent),
        trackBorderColor: const WidgetStatePropertyAll(Colors.transparent),
        crossAxisMargin: 2.5,
        mainAxisMargin: 6.0,
        minThumbLength: 36.0,
        interactive: true,
      ),
      progressIndicatorTheme: ProgressIndicatorThemeData(color: p.primary),
      cardTheme: CardThemeData(
        color: p.card,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(QingyaRadius.md),
          side: BorderSide(color: p.hairline),
        ),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: p.cardElevated,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(QingyaRadius.lg),
          side: BorderSide(color: p.hairline),
        ),
        titleTextStyle: text(16, weight: FontWeight.w600),
        contentTextStyle: text(13.5, color: p.textSecondary, height: 1.5),
        actionsPadding: const EdgeInsets.fromLTRB(20, 4, 20, 18),
      ),
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        backgroundColor: p.isDark ? p.cardElevated : p.textPrimary,
        contentTextStyle: text(
          13,
          color: p.isDark ? p.textPrimary : Colors.white,
        ),
        actionTextColor: p.isDark ? p.primary : const Color(0xFF93C5FD),
        elevation: 6,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(QingyaRadius.sm),
          side: BorderSide(color: p.hairline),
        ),
      ),
      popupMenuTheme: PopupMenuThemeData(
        color: p.cardElevated,
        surfaceTintColor: Colors.transparent,
        elevation: 10,
        shadowColor: p.shadowStrong,
        textStyle: text(13),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(QingyaRadius.md),
          side: BorderSide(color: p.hairline),
        ),
      ),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: p.cardElevated,
        surfaceTintColor: Colors.transparent,
        showDragHandle: false,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(
            top: Radius.circular(QingyaRadius.lg),
          ),
        ),
      ),
      chipTheme: ChipThemeData(
        backgroundColor: p.surfaceSubtle,
        selectedColor: p.textPrimary,
        disabledColor: p.surfaceSubtle.withValues(alpha: 0.5),
        side: BorderSide.none,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(QingyaRadius.pill),
        ),
        labelStyle: text(12.5, weight: FontWeight.w500, color: p.textSecondary),
        secondaryLabelStyle: text(
          12.5,
          weight: FontWeight.w600,
          color: p.card,
        ),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        showCheckmark: false,
      ),
      checkboxTheme: CheckboxThemeData(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(5)),
        side: BorderSide(color: p.border, width: 1.4),
        fillColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) return p.textPrimary;
          return Colors.transparent;
        }),
        checkColor: WidgetStatePropertyAll(p.card),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          foregroundColor: p.primary,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(QingyaRadius.sm),
          ),
          textStyle: text(13, weight: FontWeight.w600),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: p.surfaceSubtle,
        hintStyle: text(13.5, color: p.textTertiary),
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 14,
          vertical: 12,
        ),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(QingyaRadius.sm),
          borderSide: BorderSide.none,
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(QingyaRadius.sm),
          borderSide: BorderSide(color: p.hairline),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(QingyaRadius.sm),
          borderSide: BorderSide(
            color: p.primary.withValues(alpha: 0.7),
            width: 1.4,
          ),
        ),
      ),
      switchTheme: SwitchThemeData(
        thumbColor: const WidgetStatePropertyAll(Colors.white),
        trackColor: WidgetStateProperty.resolveWith((states) {
          return states.contains(WidgetState.selected)
              ? p.primary
              : p.switchTrackOff;
        }),
        trackOutlineColor: const WidgetStatePropertyAll(Colors.transparent),
        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          backgroundColor: p.textPrimary,
          foregroundColor: p.card,
          disabledBackgroundColor: p.surfaceSubtle,
          disabledForegroundColor: p.textTertiary,
          elevation: 0,
          minimumSize: const Size(0, 44),
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(QingyaRadius.sm),
          ),
          textStyle: text(13.5, weight: FontWeight.w600),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          foregroundColor: p.textPrimary,
          backgroundColor: p.card,
          minimumSize: const Size(0, 42),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
          side: BorderSide(color: p.border),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(QingyaRadius.sm),
          ),
          textStyle: text(13, weight: FontWeight.w500),
        ),
      ),
      segmentedButtonTheme: SegmentedButtonThemeData(
        style: ButtonStyle(
          backgroundColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.selected)) return p.card;
            return p.surfaceSubtle;
          }),
          foregroundColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.selected)) return p.textPrimary;
            return p.textSecondary;
          }),
          side: WidgetStatePropertyAll(BorderSide(color: p.hairline)),
          shape: WidgetStatePropertyAll(
            RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(QingyaRadius.sm),
            ),
          ),
          textStyle: WidgetStatePropertyAll(text(12.5, weight: FontWeight.w600)),
          padding: const WidgetStatePropertyAll(
            EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          ),
        ),
      ),
    );
  }
}

/// 共享轴横向路由转场（基于官方 `animations` 库，清晰表达页面层级进退并尊重精简动效）。
class _QingyaPageTransitionsBuilder extends PageTransitionsBuilder {
  const _QingyaPageTransitionsBuilder();

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    if (route.isFirst || QingyaMotion.isReduced(context)) return child;
    return SharedAxisTransition(
      animation: animation,
      secondaryAnimation: secondaryAnimation,
      transitionType: SharedAxisTransitionType.horizontal,
      fillColor: Colors.transparent,
      child: child,
    );
  }
}
