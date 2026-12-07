import '../domain/models.dart';

export 'agent_meta.dart';

/// 紧凑大数格式化：999 -> 999 / 12,340 -> 1.2万 / 150,000,000 -> 1.5亿。
String formatCompactInt(int n) {
  if (n >= 100000000) return '${(n / 100000000).toStringAsFixed(1)}亿';
  if (n >= 10000) return '${(n / 10000).toStringAsFixed(1)}万';
  if (n >= 1000) {
    final s = n.toString();
    final buf = StringBuffer();
    for (var i = 0; i < s.length; i++) {
      if (i > 0 && (s.length - i) % 3 == 0) buf.write(',');
      buf.write(s[i]);
    }
    return buf.toString();
  }
  return '$n';
}

/// Token 紧凑展示：`<1k` 原样 / `x.xk` / `x.xM` / `x.xB`。
String formatTokens(int? realUsage, {String empty = '—'}) {
  if (realUsage == null || realUsage <= 0) return empty;
  if (realUsage < 1000) return '$realUsage';
  if (realUsage < 1000000) {
    final v = realUsage / 1000.0;
    final s = v >= 100 ? v.toStringAsFixed(0) : _trimZero(v);
    return '${s}k';
  }
  if (realUsage < 1000000000) {
    final v = realUsage / 1000000.0;
    final s = v >= 100 ? v.toStringAsFixed(0) : _trimZero(v);
    return '${s}M';
  }
  final v = realUsage / 1000000000.0;
  final s = v >= 100 ? v.toStringAsFixed(0) : _trimZero(v);
  return '${s}B';
}

/// 坐标轴短刻度（避免纵轴文字过宽）。
String formatAxisNumber(double value) {
  if (value <= 0) return '0';
  if (value >= 1000000000) return '${_trimZero(value / 1e9)}B';
  if (value >= 1000000) return '${_trimZero(value / 1e6)}M';
  if (value >= 1000) return '${_trimZero(value / 1e3)}k';
  if (value < 1) return value.toStringAsFixed(2);
  return value.toStringAsFixed(0);
}

String formatUsd(double? cost, {bool priced = true}) {
  if (cost == null) return priced ? '\$0.00' : '未定价';
  if (cost == 0) return '\$0.00';
  if (cost < 0.01) return '\$${cost.toStringAsFixed(4)}';
  if (cost >= 100) return '\$${cost.toStringAsFixed(1)}';
  return '\$${cost.toStringAsFixed(2)}';
}

String formatPercent(double? rate) {
  if (rate == null) return '—';
  return '${(rate * 100).clamp(0, 100).toStringAsFixed(1)}%';
}

/// 按秒格式化持续时长：`<1s` / `Ns` / `Nm Ns` / `Nh Nm`。
String formatDurationSeconds(int seconds) {
  if (seconds <= 0) return '—';
  if (seconds < 60) return '${seconds}s';
  final minutes = seconds ~/ 60;
  final remSec = seconds % 60;
  if (minutes < 60) {
    return remSec == 0 ? '${minutes}m' : '${minutes}m ${remSec}s';
  }
  final hours = minutes ~/ 60;
  final remMin = minutes % 60;
  if (hours < 24) {
    return remMin == 0 ? '${hours}h' : '${hours}h ${remMin}m';
  }
  final days = hours ~/ 24;
  final remHours = hours % 24;
  return remHours == 0 ? '${days}d' : '${days}d ${remHours}h';
}

/// 按毫秒格式化单次调用耗时：`420ms` / `1.85s` / `1m 12s`。
String formatDurationMs(int ms, {String empty = '—'}) {
  if (ms <= 0) return empty;
  if (ms < 1000) return '${ms}ms';
  if (ms < 60000) {
    final sec = ms / 1000.0;
    return sec >= 10 ? '${sec.toStringAsFixed(1)}s' : '${sec.toStringAsFixed(2)}s';
  }
  return formatDurationSeconds((ms + 500) ~/ 1000);
}

/// 格式化首字延时（毫秒），无数据时固定展示 `--`。
String formatTtftMs(int? ms, {String empty = '--'}) {
  if (ms == null || ms <= 0) return empty;
  return formatDurationMs(ms, empty: empty);
}

/// 格式化生成速度（每秒词元数），无数据时固定展示 `--`。
String formatTps(double? tps, {String empty = '--', bool withUnit = true}) {
  if (tps == null || tps <= 0) return empty;
  final numStr = tps >= 100 ? tps.toStringAsFixed(0) : tps.toStringAsFixed(1);
  return withUnit ? '$numStr tok/s' : numStr;
}

/// 速度计算口径短标签。
String formatTpsModeLabel(String mode) {
  switch (mode) {
    case 'stream':
      return '纯解码';
    case 'whole':
      return '含等待';
    default:
      return '';
  }
}

/// 格式化缓存节省金额，无节省或未定价时展示 `--`。
String formatCacheSavedUsd(double? saved, {String empty = '--'}) {
  if (saved == null || saved <= 0) return empty;
  return formatUsd(saved);
}

/// 长上下文档位短标签。
String formatPromptTierLabel(int tier) {
  if (tier >= 2) return '>200k';
  if (tier == 1) return '>128k';
  return '';
}

/// 持续时长：`<1m` / `Nm` / `Nh Nm` / `Nd`；无开始时间返回 `—`。
String formatDurationShort(DateTime? startedAt, {DateTime? now}) {
  if (startedAt == null) return '—';
  final base = now ?? DateTime.now();
  var minutes = base.difference(startedAt.toLocal()).inMinutes;
  if (minutes < 0) minutes = 0;
  if (minutes < 1) return '<1m';
  if (minutes < 60) return '${minutes}m';
  final hours = minutes ~/ 60;
  final rem = minutes % 60;
  if (hours < 24) {
    return rem == 0 ? '${hours}h' : '${hours}h ${rem}m';
  }
  return '${hours ~/ 24}d';
}

/// 相对时间：刚刚 / N 分钟前 / N 小时前 / N 天前。
String formatRelativeTime(DateTime? time, {String empty = '暂无记录'}) {
  if (time == null) return empty;
  final diff = DateTime.now().difference(time.toLocal());
  final sec = diff.inSeconds;
  if (sec < 45) return '刚刚';
  if (sec < 90) return '1 分钟前';
  if (sec < 3600) return '${sec ~/ 60} 分钟前';
  if (sec < 5400) return '1 小时前';
  if (sec < 86400) return '${sec ~/ 3600} 小时前';
  return '${sec ~/ 86400} 天前';
}

String formatClockTime(DateTime? time) {
  if (time == null) return '--:--';
  final l = time.toLocal();
  final h = l.hour.toString().padLeft(2, '0');
  final m = l.minute.toString().padLeft(2, '0');
  return '$h:$m';
}

String formatClockTimeWithSeconds(DateTime? time) {
  if (time == null) return '--:--:--';
  final l = time.toLocal();
  final h = l.hour.toString().padLeft(2, '0');
  final m = l.minute.toString().padLeft(2, '0');
  final s = l.second.toString().padLeft(2, '0');
  return '$h:$m:$s';
}

String formatDateTimeCompact(DateTime? time, {bool includeYear = false}) {
  if (time == null) return '—';
  final l = time.toLocal();
  final y = l.year.toString().padLeft(4, '0');
  final mo = l.month.toString().padLeft(2, '0');
  final d = l.day.toString().padLeft(2, '0');
  final t = formatClockTimeWithSeconds(l);
  return includeYear ? '$y-$mo-$d $t' : '$mo-$d $t';
}

String platformDisplayName(String? platform) {
  switch ((platform ?? '').trim().toLowerCase()) {
    case 'linux':
      return 'Linux';
    case 'windows':
    case 'win32':
    case 'win':
      return 'Windows';
    case 'darwin':
    case 'macos':
    case 'mac':
      return 'macOS';
    case 'android':
      return 'Android';
    case 'ios':
      return 'iOS';
    case '':
      return '未知系统';
    default:
      final raw = platform!.trim();
      return raw.isEmpty ? '未知系统' : raw[0].toUpperCase() + raw.substring(1);
  }
}

String shortProjectName(Session s) {
  final raw = s.cwd.trim().isNotEmpty ? s.cwd.trim() : s.displayName.trim();
  if (raw.isEmpty) return s.sessionId;
  final norm = raw.replaceAll('\\', '/');
  final parts = norm.split('/').where((e) => e.isNotEmpty).toList();
  if (parts.isEmpty) return raw;
  if (parts.length >= 2 && parts.last.length < 4) {
    return '${parts[parts.length - 2]}/${parts.last}';
  }
  return parts.last;
}

String _trimZero(double v) {
  final fixed = v.toStringAsFixed(1);
  return fixed.endsWith('.0') ? fixed.substring(0, fixed.length - 2) : fixed;
}
