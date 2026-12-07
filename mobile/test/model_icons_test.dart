import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/domain/model_meta.dart';
import 'package:qingya/theme/qingya_theme.dart';
import 'package:qingya/ui/widgets/common/dashboard_card.dart';
import 'package:qingya/ui/widgets/common/model_icon.dart';

void main() {
  group('official model icon assets contract', () {
    test('all built-in model families map to valid compilable SVG assets',
        () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      expect(knownModelIconSpecs.length, 26);

      for (final spec in knownModelIconSpecs) {
        final file = File(spec.assetPath);
        expect(
          file.existsSync(),
          isTrue,
          reason: 'missing model icon file: ${spec.assetPath}',
        );
        expect(file.lengthSync(), greaterThan(100));

        if (spec.isSvg) {
          final raw = file.readAsStringSync();
          expect(raw, contains('<svg'), reason: spec.familyId);
          expect(raw, contains('viewBox='), reason: spec.familyId);
          expect(
            raw.contains('<filter') || raw.contains('feGaussianBlur'),
            isFalse,
            reason: 'filter unsupported by flutter_svg: ${spec.familyId}',
          );
          final picture = await vg.loadPicture(SvgStringLoader(raw), null);
          expect(picture.size.width, greaterThan(0), reason: spec.familyId);
          expect(picture.size.height, greaterThan(0), reason: spec.familyId);
          picture.picture.dispose();
        }
      }
    });
  });

  group('two-layer model keyword and vendor prefix matching', () {
    test('matches bare model names accurately', () {
      const cases = <String, String>{
        'claude-sonnet-4-6': 'claude',
        'claude-opus-4.5': 'claude',
        'gpt-5.4': 'openai',
        'gpt-4o-mini': 'openai',
        'o1-preview': 'openai',
        'o3-mini': 'openai',
        'o4-mini-high': 'openai',
        'codex-mini-latest': 'openai',
        'gemini-2.5-pro': 'gemini',
        'gemma-3-27b-it': 'gemma',
        'deepseek-v4-pro': 'deepseek',
        'qwen3-coder-plus': 'qwen',
        'qwq-32b': 'qwen',
        'kimi-k2.5': 'kimi',
        'glm-5': 'zhipu',
        'chatglm3-6b': 'zhipu',
        'grok-4': 'grok',
        'llama-4-maverick': 'meta',
        'codestral-2501': 'mistral',
        'devstral-small': 'mistral',
        'minimax-m2.5': 'minimax',
        'abab6.5s-chat': 'minimax',
        'doubao-1.5-pro': 'doubao',
        'doubao-seed-code': 'doubao',
        'step-2-16k': 'stepfun',
        'command-a-03-2025': 'cohere',
        'nova-pro-v1': 'nova',
        'nemotron-ultra-253b': 'nvidia',
        'sonar-pro': 'perplexity',
        'hunyuan-turbos-latest': 'hunyuan',
        'ernie-4.5-turbo': 'wenxin',
        'yi-lightning': 'yi',
        'spark-max': 'spark',
        'baichuan4-air': 'baichuan',
        'internlm3-8b-instruct': 'internlm',
        'mimo-v2-flash': 'xiaomimimo',
        'longcat-flash-chat': 'longcat',
      };

      for (final entry in cases.entries) {
        final hit = resolveModelIconSpec(entry.key);
        expect(
          hit?.familyId,
          entry.value,
          reason: 'model "${entry.key}" expected ${entry.value}',
        );
      }
    });

    test('handles gateway relays, sub-brands, and vendor prefix fallbacks', () {
      expect(
        resolveModelIconSpec('openrouter/anthropic/claude-opus-4.6')?.familyId,
        'claude',
      );
      expect(
        resolveModelIconSpec('bedrock/us.anthropic.claude-3-7-sonnet')
            ?.familyId,
        'claude',
      );
      expect(
        resolveModelIconSpec('dashscope/deepseek-r1')?.familyId,
        'deepseek',
      );
      expect(
        resolveModelIconSpec('volcengine/deepseek-v3')?.familyId,
        'deepseek',
      );
      expect(
        resolveModelIconSpec('azure/gpt-4o')?.familyId,
        'openai',
      );
      expect(
        resolveModelIconSpec('ollama/qwen2.5-coder:32b')?.familyId,
        'qwen',
      );
      expect(
        resolveModelIconSpec('google/gemma-3-12b')?.familyId,
        'gemma',
      );
      expect(
        resolveModelIconSpec('nvidia/llama-3.1-nemotron-70b')?.familyId,
        'nvidia',
      );
      expect(
        resolveModelIconSpec('openai/nova-pro')?.familyId,
        'openai',
      );
      expect(
        resolveModelIconSpec('anthropic/future-next')?.familyId,
        'claude',
      );
      expect(
        resolveModelIconSpec('x-ai/experimental-1')?.familyId,
        'grok',
      );
    });

    test('protects word boundaries and falls back cleanly on unknown models',
        () {
      expect(resolveModelIconSpec(''), isNull);
      expect(resolveModelIconSpec('unknown'), isNull);
      expect(resolveModelIconSpec('—'), isNull);
      expect(resolveModelIconSpec('my-custom-pro-v2'), isNull);
      expect(resolveModelIconSpec('bio3-classifier'), isNull);
      expect(resolveModelIconSpec('koyi-internal-v1'), isNull);
      expect(resolveModelIconSpec('footstep-encoder'), isNull);
      expect(resolveModelIconSpec('supernova-custom'), isNull);
    });
  });

  group('ModelIcon widget rendering', () {
    testWidgets('renders color, monochrome, framed, filter pill, and fallback',
        (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: QingyaTheme.dark(),
          home: Scaffold(
            body: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const ModelIcon(model: 'openai/gpt-5.4', size: 16),
                const ModelIcon(model: 'anthropic/claude-sonnet-4.6', size: 16),
                const ModelIcon(
                  model: 'deepseek-v4-pro',
                  size: 18,
                  framed: true,
                ),
                const ModelIcon(model: 'my-custom-model-v1', size: 16),
                FilterPill(
                  label: 'gpt-5.4',
                  selected: true,
                  model: 'gpt-5.4',
                  onTap: () {},
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.byType(SvgPicture), findsNWidgets(4));
      expect(find.byIcon(Icons.auto_awesome_mosaic_outlined), findsOneWidget);
      expect(find.text('gpt-5.4'), findsOneWidget);
    });
  });
}
