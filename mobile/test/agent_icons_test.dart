import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/domain/agent_meta.dart';
import 'package:qingya/theme/qingya_theme.dart';
import 'package:qingya/ui/widgets/common/agent_icon.dart';
import 'package:qingya/ui/widgets/common/dashboard_card.dart';

void main() {
  group('official agent icon assets contract', () {
    test('all 26 known agents map to existing valid icon assets', () {
      expect(knownUsageAgentSlugs.length, 26);

      for (final slug in knownUsageAgentSlugs) {
        final spec = agentIconSpec(slug);
        expect(spec, isNotNull, reason: 'missing icon spec for $slug');

        final file = File(spec!.assetPath);
        expect(
          file.existsSync(),
          isTrue,
          reason: 'missing icon asset file on disk: ${spec.assetPath}',
        );
        expect(
          file.lengthSync(),
          greaterThan(100),
          reason: 'icon asset too small: ${spec.assetPath}',
        );

        if (spec.isSvg) {
          final svg = file.readAsStringSync();
          expect(svg, contains('<svg'), reason: 'invalid svg: $slug');
          expect(svg, contains('viewBox='), reason: 'missing viewBox: $slug');
          expect(
            svg.contains('<filter') || svg.contains('feGaussianBlur'),
            isFalse,
            reason: 'svg filter unsupported by flutter_svg: $slug',
          );
          expect(
            svg.contains('<style'),
            isFalse,
            reason: 'css style tag in svg should be normalized: $slug',
          );
        } else {
          final bytes = file.readAsBytesSync();
          // PNG magic header
          expect(bytes.take(4).toList(), [0x89, 0x50, 0x4E, 0x47]);
        }
      }
    });

    test('all 24 official SVG files compile cleanly with flutter_svg',
        () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      for (final slug in knownUsageAgentSlugs) {
        final spec = agentIconSpec(slug)!;
        if (!spec.isSvg) continue;
        final rawSvg = File(spec.assetPath).readAsStringSync();
        final loader = SvgStringLoader(rawSvg);
        final picture = await vg.loadPicture(loader, null);
        expect(
          picture.size.width,
          greaterThan(0),
          reason: 'zero width parsed for $slug',
        );
        expect(
          picture.size.height,
          greaterThan(0),
          reason: 'zero height parsed for $slug',
        );
        picture.picture.dispose();
      }
    });

    test('unknown agent falls back gracefully to null spec and shortcode badge',
        () async {
      expect(agentIconSpec(''), isNull);
      expect(agentIconSpec('unknown'), isNull);
      expect(agentIconSpec('custom-future-cli'), isNull);
    });
  });

  group('AgentIcon widget rendering', () {
    Widget wrap(Widget child, {ThemeData? theme}) {
      return MaterialApp(
        theme: theme ?? QingyaTheme.light(),
        home: Scaffold(body: Center(child: child)),
      );
    }

    testWidgets('renders SVG, PNG, monochrome, framed, and fallback badges',
        (tester) async {
      await tester.pumpWidget(
        wrap(
          Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const AgentIcon(agent: 'claude', size: 16),
              const AgentIcon(agent: 'opencode', size: 16),
              const AgentIcon(agent: 'antigravity', size: 16, framed: true),
              const AgentIcon(agent: 'workbuddy', size: 16, framed: true),
              const AgentIcon(agent: 'custom-future-cli', size: 18),
              const AgentBadge(agent: 'codex'),
              FilterPill(
                label: 'Gemini CLI',
                selected: true,
                agent: 'gemini',
                onTap: () {},
              ),
              FilterPill(
                label: 'OpenCode',
                selected: true,
                agent: 'opencode',
                onTap: () {},
              ),
            ],
          ),
          theme: QingyaTheme.dark(),
        ),
      );
      await tester.pump();

      expect(find.byType(SvgPicture), findsNWidgets(5));
      expect(find.byType(Image), findsNWidgets(2));
      expect(find.text('CU'), findsOneWidget);
      expect(find.text('Codex'), findsOneWidget);
      expect(find.text('Gemini CLI'), findsOneWidget);
    });
  });
}
