import 'dart:async';

import 'island_ipc_models.dart';

/// Web / 非 IO 平台的灵动岛子进程宿主空实现。
class IslandProcessHost {
  IslandProcessHost._();

  static final IslandProcessHost instance = IslandProcessHost._();

  Stream<IslandRemoteEvent> get events => const Stream.empty();
  bool get isConnected => false;
  int? get listenPort => null;

  Future<void> syncState(IslandRemoteSnapshot snapshot) async {}
  Future<void> resetPresentation() async {}
  Future<String> fetchMainMonitorDevice() async => '';
  Future<void> shutdown() async {}
}
