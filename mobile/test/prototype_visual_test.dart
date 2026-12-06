import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/app.dart';
import 'package:qingya/data/prefs/settings_store.dart';
import 'package:qingya/theme/qingya_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<void> _loadCjkFonts() async {
  // Local extracts of Noto Sans CJK SC (gitignored). Theme falls back to these names.
  const faces = <String, String>{
    'Noto Sans CJK SC': 'test/fonts/NotoSansCJK-SC-Regular.otf',
    'Noto Sans SC': 'test/fonts/NotoSansCJK-SC-Regular.otf',
  };
  for (final entry in faces.entries) {
    final file = File(entry.value);
    if (!file.existsSync()) {
      // ignore: avoid_print
      print('skip font ${entry.key}: missing ${entry.value}');
      continue;
    }
    final bytes = await file.readAsBytes();
    final data = ByteData.sublistView(bytes);
    final loader = FontLoader(entry.key)..addFont(Future.value(data));
    await loader.load();
  }
}

void main() {
  setUpAll(() async {
    await _loadCjkFonts();
  });

  Future<Finder> pumpApp(
    WidgetTester tester, {
    required Map<String, Object> preferences,
  }) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    SharedPreferences.setMockInitialValues(preferences);
    final sharedPreferences = await SharedPreferences.getInstance();

    // flutter_test defaults to Ahem (boxes for every glyph). Force a real font.
    const cjk = 'Noto Sans CJK SC';
    final base = QingyaTheme.light();
    final screenshotTheme = base.copyWith(
      textTheme: base.textTheme.apply(fontFamily: cjk),
      primaryTextTheme: base.primaryTextTheme.apply(fontFamily: cjk),
      appBarTheme: base.appBarTheme.copyWith(
        titleTextStyle: base.appBarTheme.titleTextStyle?.copyWith(
          fontFamily: cjk,
        ),
      ),
    );
    final boundaryKey = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: boundaryKey,
        child: ProviderScope(
          overrides: [
            sharedPrefsProvider.overrideWithValue(sharedPreferences),
          ],
          child: DefaultTextStyle.merge(
            style: const TextStyle(fontFamily: cjk),
            child: QingyaApp(theme: screenshotTheme),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 800));
    return find.byKey(boundaryKey);
  }

  testWidgets('prototype main screens', (tester) async {
    final boundary = await pumpApp(
      tester,
      preferences: const {'demo_mode': true},
    );

    // 1. 首页总览
    await expectLater(boundary, matchesGoldenFile('goldens/home.png'));

    // 2. 实时会话与历史入口
    await tester.tap(find.text('会话'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byTooltip('历史会话'), findsOneWidget);

    // 3. 设备列表与详情推入
    await tester.tap(find.text('设备'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 300));
    await expectLater(boundary, matchesGoldenFile('goldens/devices.png'));

    await tester.tap(find.text('ThinkPad-X1').first);
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 300));
    await expectLater(boundary, matchesGoldenFile('goldens/device_detail.png'));

    // 返回设备页后点顶栏右上角设置图标进入设置页
    await tester.tap(find.byTooltip('返回').first);
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 300));

    await tester.tap(find.byTooltip('设置').first);
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 300));
    await expectLater(boundary, matchesGoldenFile('goldens/settings.png'));
  });

  testWidgets('prototype first-run screen', (tester) async {
    final boundary = await pumpApp(tester, preferences: const {});
    await expectLater(boundary, matchesGoldenFile('goldens/welcome.png'));
  });
}
