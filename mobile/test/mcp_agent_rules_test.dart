import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/domain/mcp_agent_rules.dart';
import 'package:qingya/theme/qingya_theme.dart';
import 'package:qingya/ui/widgets/mcp/mcp_client_dialogs.dart';

void main() {
  group('客户端路由规则片段', () {
    test('以 begin/end 包裹且不含章节编号', () {
      expect(kMCPAgentRulesBlock.startsWith('<!-- qingya begin -->'), isTrue);
      expect(kMCPAgentRulesBlock.endsWith('<!-- qingya end -->'), isTrue);
      expect(kMCPAgentRulesBlock.contains('## 6.'), isFalse);
      expect(kMCPAgentRulesBlock.contains('### 6.'), isFalse);
      // 片段里的工具名必须与网关实际暴露名一致，写错会直接调不到工具
      expect(kMCPAgentRulesBlock.contains('qingya__use_project'), isTrue);
      expect(kMCPAgentRulesBlock.contains('qingya__call_tool'), isTrue);
    });

    testWidgets('弹窗展示规则并支持一键复制', (tester) async {
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map)['text'] as String?;
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );

      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MaterialApp(
          theme: QingyaTheme.light(),
          home: Scaffold(
            body: Builder(
              builder: (ctx) => Center(
                child: FilledButton(
                  onPressed: () => showMcpAgentRulesSheet(ctx),
                  child: const Text('打开规则'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('打开规则'));
      await tester.pumpAndSettle();
      expect(find.text('客户端路由规则片段'), findsOneWidget);
      expect(find.byType(SelectableText), findsOneWidget);

      await tester.tap(find.text('复制规则'));
      await tester.pumpAndSettle();
      expect(copied, kMCPAgentRulesBlock);

      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();
      expect(find.text('客户端路由规则片段'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });
}
