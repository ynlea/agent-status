import '../../domain/models.dart';

/// Web / 非 IO 平台的后台监测桥接空实现。
class MonitorBridge {
  MonitorBridge._();

  static String? lastError;
  static String lastStatus = '网页预览模式';

  static Future<void> apply(AppSettings settings) async {
    lastStatus = '网页预览模式';
  }

  static Future<Map<String, dynamic>> status() async => {'configured': false};

  static Future<void> stop() async {}
}
