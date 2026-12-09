import '../../../data/desktop/desktop_monitor.dart';
import '../../../data/prefs/active_connection.dart';
import 'local_path_picker_stub.dart'
    if (dart.library.io) 'local_path_picker_io.dart' as impl;

/// 当前运行环境是否支持调用系统原生目录/文件选择器。
bool get supportsLocalNativePathPicker => impl.supportsLocalNativePathPicker;

/// 判断当前选中的目标设备是否为本机桌面环境（仅本机允许调用原生选择器，远端回退为路径输入框）。
bool canBrowseLocalMachinePaths({
  required ActiveConnection connection,
  String? machineId,
}) {
  if (!supportsLocalNativePathPicker) return false;
  if (connection.isLocalMode) return true;
  final mid = (machineId ?? '').trim();
  if (mid.isEmpty) return false;
  return DesktopMonitorController.instance.isLocalMachine(mid);
}

/// 打开系统原生目录选择弹窗（取消或环境不支持时返回 null）。
Future<String?> pickLocalDirectory({
  String dialogTitle = '选择目录',
}) =>
    impl.pickLocalDirectoryImpl(dialogTitle: dialogTitle);

/// 打开系统原生归档文件选择弹窗（.zip / .tar.gz / .tgz）。
Future<String?> pickLocalSkillArchiveFile({
  String dialogTitle = '选择技能归档包',
}) =>
    impl.pickLocalArchiveFileImpl(dialogTitle: dialogTitle);
