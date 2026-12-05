import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../domain/models.dart';

/// 浅色静态别名，兼容旧引用；新组件请统一使用 `context.qingya`。
class QingyaColors {
  static const scaffold = Color(0xFFFAFAFB);
  static const card = Color(0xFFFFFFFF);
  static const primary = Color(0xFF4F5BD5);
  static const primaryDark = Color(0xFF3D48B8);
  static const primarySoft = Color(0xFFEEF0FD);
  static const device = Color(0xFF4F5BD5);
  static const deviceSoft = Color(0xFFEEF0FD);
  static const textPrimary = Color(0xFF111318);
  static const textSecondary = Color(0xFF4E5565);
  static const confirm = Color(0xFFDC2626);
  static const confirmSoft = Color(0xFFFEF2F2);
  static const working = Color(0xFFD97706);
  static const workingSoft = Color(0xFFFFFBEB);
  static const done = Color(0xFF16A34A);
  static const doneSoft = Color(0xFFF0FDF4);
  static const idle = Color(0xFF64748B);
  static const idleSoft = Color(0xFFF1F5F9);
  static const online = Color(0xFF16A34A);
  static const offline = Color(0xFF94A3B8);
  static const divider = Color(0xFFEEF0F4);
  static const navInactive = Color(0xFF64748B);
  static const shadow = Color(0x080F172A);
  static const border = Color(0xFFE4E7EC);
}

/// 现代精致仪表盘语义色板（深浅双主题同等精修）。
@immutable
class QingyaPalette extends ThemeExtension<QingyaPalette> {
  const QingyaPalette({
    required this.brightness,
    required this.scaffold,
    required this.card,
    required this.surfaceSubtle,
    required this.surfaceHover,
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
  final Color scaffold;
  final Color card;
  final Color surfaceSubtle;
  final Color surfaceHover;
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

  /// 图表多系列高对比和谐色板。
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
        return isDark ? const Color(0xFF38BDF8) : const Color(0xFF0284C7);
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
        return textSecondary;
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
    scaffold: Color(0xFFFAFAFB),
    card: Color(0xFFFFFFFF),
    surfaceSubtle: Color(0xFFF4F5F7),
    surfaceHover: Color(0xFFECEEF2),
    primary: Color(0xFF4F5BD5),
    primaryDark: Color(0xFF3D48B8),
    primarySoft: Color(0xFFEEF0FD),
    device: Color(0xFF4F5BD5),
    deviceSoft: Color(0xFFEEF0FD),
    textPrimary: Color(0xFF111318),
    textSecondary: Color(0xFF4E5565),
    textTertiary: Color(0xFF848C9C),
    confirm: Color(0xFFDC2626),
    confirmSoft: Color(0xFFFEF2F2),
    working: Color(0xFFD97706),
    workingSoft: Color(0xFFFFFBEB),
    done: Color(0xFF16A34A),
    doneSoft: Color(0xFFF0FDF4),
    idle: Color(0xFF64748B),
    idleSoft: Color(0xFFF1F5F9),
    online: Color(0xFF16A34A),
    offline: Color(0xFF94A3B8),
    divider: Color(0xFFEEF0F4),
    navInactive: Color(0xFF64748B),
    shadow: Color(0x080F172A),
    border: Color(0xFFE4E7EC),
    switchTrackOff: Color(0xFFD0D5DD),
    bubbleFill: Color(0xFFFFFFFF),
    agentClaude: Color(0xFFD97757),
    agentClaudeSoft: Color(0xFFFDF2EE),
    agentCodex: Color(0xFF0F9D7A),
    agentCodexSoft: Color(0xFFECFDF5),
    agentOpencode: Color(0xFF2563EB),
    agentOpencodeSoft: Color(0xFFEFF6FF),
    agentPi: Color(0xFF7C3AED),
    agentPiSoft: Color(0xFFF5F3FF),
    chartRose: Color(0xFFDB2777),
  );

  static const dark = QingyaPalette(
    brightness: Brightness.dark,
    scaffold: Color(0xFF090A0D),
    card: Color(0xFF111318),
    surfaceSubtle: Color(0xFF171A21),
    surfaceHover: Color(0xFF1E222B),
    primary: Color(0xFF6E7BF2),
    primaryDark: Color(0xFF8C97F8),
    primarySoft: Color(0xFF1D213B),
    device: Color(0xFF6E7BF2),
    deviceSoft: Color(0xFF1D213B),
    textPrimary: Color(0xFFE6E8EE),
    textSecondary: Color(0xFF969EAE),
    textTertiary: Color(0xFF646C7C),
    confirm: Color(0xFFF87171),
    confirmSoft: Color(0xFF2A1519),
    working: Color(0xFFFBBF24),
    workingSoft: Color(0xFF2A2212),
    done: Color(0xFF34D399),
    doneSoft: Color(0xFF10281E),
    idle: Color(0xFF64748B),
    idleSoft: Color(0xFF191D26),
    online: Color(0xFF34D399),
    offline: Color(0xFF525A69),
    divider: Color(0xFF1C2029),
    navInactive: Color(0xFF6B7280),
    shadow: Color(0x00000000),
    border: Color(0xFF232732),
    switchTrackOff: Color(0xFF2D3342),
    bubbleFill: Color(0xFF171A21),
    agentClaude: Color(0xFFE58C6F),
    agentClaudeSoft: Color(0xFF2B1D19),
    agentCodex: Color(0xFF34D399),
    agentCodexSoft: Color(0xFF112922),
    agentOpencode: Color(0xFF60A5FA),
    agentOpencodeSoft: Color(0xFF142338),
    agentPi: Color(0xFFA78BFA),
    agentPiSoft: Color(0xFF221C38),
    chartRose: Color(0xFFF472B6),
  );

  @override
  QingyaPalette copyWith({
    Brightness? brightness,
    Color? scaffold,
    Color? card,
    Color? surfaceSubtle,
    Color? surfaceHover,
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
      scaffold: scaffold ?? this.scaffold,
      card: card ?? this.card,
      surfaceSubtle: surfaceSubtle ?? this.surfaceSubtle,
      surfaceHover: surfaceHover ?? this.surfaceHover,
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
      scaffold: mix(scaffold, other.scaffold),
      card: mix(card, other.card),
      surfaceSubtle: mix(surfaceSubtle, other.surfaceSubtle),
      surfaceHover: mix(surfaceHover, other.surfaceHover),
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

/// 等宽数字样式，用于指标卡、费用与图表刻度对齐。
const kTabularFigures = <FontFeature>[FontFeature.tabularFigures()];

class QingyaTheme {
  static ThemeData light() => _build(Brightness.light, QingyaPalette.light);

  static ThemeData dark() => _build(Brightness.dark, QingyaPalette.dark);

  static ThemeData _build(Brightness brightness, QingyaPalette p) {
    final isLight = brightness == Brightness.light;
    final desktop =
        !kIsWeb && (defaultTargetPlatform == TargetPlatform.windows);
    const winFont = 'Microsoft YaHei UI';
    const winFallback = <String>[
      'Microsoft YaHei',
      'Segoe UI',
      'PingFang SC',
      'Noto Sans CJK SC',
    ];

    TextStyle text(
      double size, {
      FontWeight weight = FontWeight.w400,
      Color? color,
      double height = 1.35,
      double? letterSpacing,
      bool tabular = false,
    }) {
      return TextStyle(
        fontFamily: desktop ? winFont : null,
        fontFamilyFallback: desktop ? winFallback : null,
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
      displayLarge: text(28, weight: FontWeight.w700, height: 1.2, tabular: true),
      displayMedium: text(24, weight: FontWeight.w700, height: 1.2, tabular: true),
      displaySmall: text(22, weight: FontWeight.w700, height: 1.25),
      headlineLarge: text(22, weight: FontWeight.w700, height: 1.25),
      headlineMedium: text(20, weight: FontWeight.w700, height: 1.25),
      headlineSmall: text(18, weight: FontWeight.w700, height: 1.3),
      titleLarge: text(16, weight: FontWeight.w700, height: 1.3),
      titleMedium: text(14.5, weight: FontWeight.w600, height: 1.35),
      titleSmall: text(13, weight: FontWeight.w600, height: 1.35),
      bodyLarge: text(14.5, height: 1.45),
      bodyMedium: text(13.5, height: 1.4),
      bodySmall: text(12, color: p.textSecondary, height: 1.35),
      labelLarge: text(13, weight: FontWeight.w600, height: 1.25),
      labelMedium: text(12, weight: FontWeight.w600, height: 1.25),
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
      fontFamily: desktop ? winFont : null,
      fontFamilyFallback: desktop
          ? winFallback
          : const ['Noto Sans CJK SC', 'Noto Sans SC', 'PingFang SC'],
      textTheme: textTheme,
      primaryTextTheme: textTheme,
      visualDensity: VisualDensity.standard,
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      extensions: [p],
    );

    return base.copyWith(
      appBarTheme: AppBarTheme(
        backgroundColor: p.scaffold,
        foregroundColor: p.textPrimary,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
        titleTextStyle: text(19, weight: FontWeight.w700, height: 1.2),
      ),
      iconTheme: IconThemeData(color: p.textPrimary, size: 20),
      primaryIconTheme: IconThemeData(color: p.primary, size: 20),
      dividerColor: p.divider,
      dividerTheme: DividerThemeData(color: p.divider, thickness: 1, space: 1),
      splashFactory: NoSplash.splashFactory,
      highlightColor: Colors.transparent,
      progressIndicatorTheme: ProgressIndicatorThemeData(color: p.primary),
      cardTheme: CardThemeData(
        color: p.card,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
          side: BorderSide(color: p.border),
        ),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: p.card,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: p.border),
        ),
        titleTextStyle: text(15.5, weight: FontWeight.w700),
        contentTextStyle: text(13, height: 1.45),
        actionsPadding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
      ),
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        backgroundColor: p.card,
        contentTextStyle: text(13),
        actionTextColor: p.primary,
        elevation: 2,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
          side: BorderSide(color: p.border),
        ),
      ),
      popupMenuTheme: PopupMenuThemeData(
        color: p.card,
        surfaceTintColor: Colors.transparent,
        elevation: 6,
        textStyle: text(13),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: p.border),
        ),
      ),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: p.card,
        surfaceTintColor: Colors.transparent,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          foregroundColor: p.primary,
          textStyle: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: isLight ? p.card : p.surfaceSubtle,
        hintStyle: text(13.5, color: p.textTertiary),
        contentPadding:
            const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide(color: p.border),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide(color: p.primary, width: 1.4),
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
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          backgroundColor: p.primary,
          foregroundColor: Colors.white,
          minimumSize: const Size.fromHeight(46),
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
          textStyle: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          foregroundColor: p.textPrimary,
          side: BorderSide(color: p.border),
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
          textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
        ),
      ),
      segmentedButtonTheme: SegmentedButtonThemeData(
        style: ButtonStyle(
          backgroundColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.selected)) {
              return p.primarySoft;
            }
            return p.surfaceSubtle;
          }),
          foregroundColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.selected)) {
              return p.primary;
            }
            return p.textSecondary;
          }),
          side: WidgetStatePropertyAll(BorderSide(color: p.border)),
          shape: WidgetStatePropertyAll(
            RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
          ),
          textStyle: const WidgetStatePropertyAll(
            TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
          ),
          visualDensity: VisualDensity.compact,
          padding: const WidgetStatePropertyAll(
            EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          ),
        ),
      ),
    );
  }
}

/// 单色 PNG 图标按主题着色（兼容保留）。
class QingyaTintIcon extends StatelessWidget {
  const QingyaTintIcon(
    this.asset, {
    super.key,
    this.size = 16,
    this.color,
  });

  final String asset;
  final double size;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final tint = color ?? context.qingya.textSecondary;
    return ColorFiltered(
      colorFilter: ColorFilter.mode(tint, BlendMode.srcIn),
      child: Image.asset(
        asset,
        width: size,
        height: size,
        filterQuality: FilterQuality.high,
        isAntiAlias: true,
      ),
    );
  }
}
