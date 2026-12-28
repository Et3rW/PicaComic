import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/foundation/page_translation/translation_settings.dart';
import 'package:pica_comic/foundation/page_translation/translator.dart';

import 'support/fake_http.dart';

// What is sent to each kind of translation service and how its answers,
// refusals and errors are read. No request leaves the machine.
void main() {
  final http = useFakeHttp();
  final zh = TargetLanguage.of('zh');
  const lines = ['WHAT ARE YOU DOING HERE?', 'LATER THAT DAY'];
  final answer = jsonEncode({
    'translations': ['你在这里做什么？', '当天晚些时候'],
  });

  TranslatorProvider provider(TranslatorKind kind,
          {String url = '', String key = 'secret', String model = 'm1'}) =>
      TranslatorProvider(
          id: 'p', name: 'test', kind: kind, url: url, key: key, model: model);

  Map<String, dynamic> body() =>
      Map<String, dynamic>.from(http.requests.last.data as Map);

  group('OpenAI-compatible', () {
    test('request and answer', () async {
      http.text('api.example/v1/chat/completions', jsonEncode({
        'choices': [
          {
            'finish_reason': 'stop',
            'message': {'role': 'assistant', 'content': answer},
          },
        ],
      }));
      final result = await Translator(
              provider(TranslatorKind.openai, url: 'https://api.example/v1/'))
          .translate(lines, zh);
      expect(result, ['你在这里做什么？', '当天晚些时候']);

      final request = http.requests.last;
      expect(request.uri.toString(),
          'https://api.example/v1/chat/completions');
      expect(request.headers['Authorization'], 'Bearer secret');
      expect(body()['model'], 'm1');
      final messages = body()['messages'] as List;
      expect(messages[0]['role'], 'system');
      expect(messages[0]['content'], contains('译成简体中文'));
      expect(messages[0]['content'], isNot(contains(r'$target')));
      expect(jsonDecode(messages[1]['content'] as String), {
        'pages': [lines],
      });
    });

    test('DeepSeek is told not to reason; others get no such field',
        () async {
      http.on('/chat/completions', (_) => FakeResponse(jsonEncode({
            'choices': [
              {'message': {'content': answer}},
            ],
            'usage': {
              'prompt_tokens': 400,
              'completion_tokens': 900,
              'completion_tokens_details': {'reasoning_tokens': 700},
            },
          })));
      final usages = <TokenUsage>[];
      Future<Map<String, dynamic>> send(String url, [ThinkingMode? mode]) async {
        await Translator(
                provider(TranslatorKind.openai, url: url)
                    .copyWith(thinking: mode),
                onUsage: usages.add)
            .translate(lines, zh);
        return body();
      }

      const deepSeek = 'https://api.deepseek.com/v1';
      expect((await send(deepSeek))['thinking'], {'type': 'disabled'});
      final low = await send(deepSeek, ThinkingMode.low);
      expect(low['reasoning_effort'], 'low');
      expect(low.containsKey('thinking'), isFalse);
      for (final sent in [
        await send(deepSeek, ThinkingMode.standard),
        await send('https://api.example/v1'),
        await send('https://notdeepseek.com/v1'),
      ]) {
        expect(sent.keys, unorderedEquals(['model', 'messages']));
      }
      expect(usages, hasLength(5));
      expect([usages[0].input, usages[0].output, usages[0].thinking],
          [400, 900, 700]);
    });

    test('a provider saved before the setting existed does not reason', () {
      final json = provider(TranslatorKind.openai).toJson()..remove('thinking');
      expect(TranslatorProvider.fromJson(json)!.thinking, ThinkingMode.off);
      final low = provider(TranslatorKind.openai)
          .copyWith(thinking: ThinkingMode.low);
      expect(TranslatorProvider.fromJson(low.toJson())!.thinking,
          ThinkingMode.low);
      expect(low.withId('x').thinking, ThinkingMode.low);
    });

    test('no key, no Authorization header (a local server)', () async {
      http.text('127.0.0.1:11434/v1/chat/completions', jsonEncode({
        'choices': [
          {
            'message': {'content': answer},
          },
        ],
      }));
      await Translator(provider(TranslatorKind.openai,
              url: 'http://127.0.0.1:11434/v1', key: ''))
          .translate(lines, zh);
      expect(http.requests.last.headers.containsKey('Authorization'), isFalse);
    });

    test('addresses are completed whichever form the user typed', () {
      expect(Translator.openAiBase('https://api.deepseek.com'),
          'https://api.deepseek.com/v1');
      expect(Translator.openAiBase('https://api.deepseek.com/'),
          'https://api.deepseek.com/v1');
      expect(Translator.openAiBase('https://api.openai.com/v1'),
          'https://api.openai.com/v1');
      expect(
          Translator.openAiBase(
              'https://open.bigmodel.cn/api/paas/v4/chat/completions'),
          'https://open.bigmodel.cn/api/paas/v4');
      expect(Translator.openAiBase(' http://127.0.0.1:11434/v1/models '),
          'http://127.0.0.1:11434/v1');
    });

    test('content filter and explicit refusal', () async {
      final translator = Translator(
          provider(TranslatorKind.openai, url: 'https://filter.example/v1'));
      http.text('filter.example/v1/chat/completions', jsonEncode({
        'choices': [
          {
            'finish_reason': 'content_filter',
            'message': {'content': ''},
          },
        ],
      }));
      await expectLater(
          translator.translate(lines, zh),
          throwsA(isA<TranslationException>()
              .having((e) => e.failure, 'failure', TranslationFailure.refused)));

      http.text('filter.example/v1/chat/completions', jsonEncode({
        'choices': [
          {
            'finish_reason': 'stop',
            'message': {'content': null, 'refusal': 'I cannot help with that'},
          },
        ],
      }));
      await expectLater(
          translator.translate(lines, zh),
          throwsA(isA<TranslationException>()
              .having((e) => e.failure, 'failure', TranslationFailure.refused)));
    });

    test('model list', () async {
      http.text('api.example/v1/models', jsonEncode({
        'data': [
          {'id': 'm1'},
          {'id': 'm2'},
        ],
      }));
      expect(
          await Translator(
                  provider(TranslatorKind.openai, url: 'https://api.example/v1'))
              .listModels(),
          ['m1', 'm2']);
    });
  });

  group('Claude', () {
    final translator = Translator(
        provider(TranslatorKind.anthropic, model: 'claude-opus-5-5'));

    test('request and answer, reasoning blocks skipped', () async {
      http.text('api.anthropic.com/v1/messages', jsonEncode({
        'stop_reason': 'end_turn',
        'content': [
          {'type': 'thinking', 'thinking': ''},
          {'type': 'text', 'text': answer},
        ],
      }));
      expect(await translator.translate(lines, zh),
          ['你在这里做什么？', '当天晚些时候']);

      final request = http.requests.last;
      expect(request.uri.toString(), 'https://api.anthropic.com/v1/messages');
      expect(request.headers['x-api-key'], 'secret');
      expect(request.headers['anthropic-version'], '2023-06-01');
      expect(request.headers.containsKey('Authorization'), isFalse);
      expect(body()['model'], 'claude-opus-5-5');
      expect(body()['max_tokens'], greaterThanOrEqualTo(4096));
      expect(body()['system'], contains('简体中文'));
      expect(body()['messages'], [
        {
          'role': 'user',
          'content': jsonEncode({
            'pages': [lines],
          }),
        },
      ]);
    });

    test('a refusal is not read as a translation', () async {
      http.text('api.anthropic.com/v1/messages', jsonEncode({
        'stop_reason': 'refusal',
        'stop_details': {'type': 'refusal', 'category': 'general_harms'},
        'content': [
          {'type': 'text', 'text': '{"translations": ["x", "y"]}'},
        ],
      }));
      await expectLater(
          translator.translate(lines, zh),
          throwsA(isA<TranslationException>()
              .having((e) => e.failure, 'failure', TranslationFailure.refused)
              .having((e) => e.message, 'message', 'general_harms')));
    });

    test('a custom address replaces the default', () async {
      http.text('gateway.example/v1/messages', jsonEncode({
        'stop_reason': 'end_turn',
        'content': [
          {'type': 'text', 'text': answer},
        ],
      }));
      await Translator(provider(TranslatorKind.anthropic,
              url: 'https://gateway.example/'))
          .translate(lines, zh);
      expect(http.urls.last, 'https://gateway.example/v1/messages');
    });

    test('model list', () async {
      http.text('api.anthropic.com/v1/models', jsonEncode({
        'data': [
          {'id': 'claude-opus-5-5', 'display_name': 'Claude Opus 5.5'},
        ],
      }));
      expect(await translator.listModels(), ['claude-opus-5-5']);
    });
  });

  group('Gemini', () {
    final translator =
        Translator(provider(TranslatorKind.gemini, model: 'gemini-x'));
    const endpoint =
        'generativelanguage.googleapis.com/v1beta/models/gemini-x:generateContent';

    test('request and answer', () async {
      http.text(endpoint, jsonEncode({
        'candidates': [
          {
            'finishReason': 'STOP',
            'content': {
              'parts': [
                {'text': 'thinking…', 'thought': true},
                {'text': answer},
              ],
            },
          },
        ],
      }));
      expect(await translator.translate(lines, zh),
          ['你在这里做什么？', '当天晚些时候']);
      final request = http.requests.last;
      expect(request.headers['x-goog-api-key'], 'secret');
      // The key is not put in the address.
      expect(request.uri.query, isEmpty);
      expect(body()['system_instruction']['parts'][0]['text'],
          contains('简体中文'));
      expect(jsonDecode(body()['contents'][0]['parts'][0]['text'] as String), {
        'pages': [lines],
      });
    });

    test('blocked prompts and blocked answers are refusals', () async {
      http.text(endpoint, jsonEncode({
        'promptFeedback': {'blockReason': 'PROHIBITED_CONTENT'},
      }));
      await expectLater(
          translator.translate(lines, zh),
          throwsA(isA<TranslationException>()
              .having((e) => e.failure, 'failure', TranslationFailure.refused)));
      http.text(endpoint, jsonEncode({
        'candidates': [
          {'finishReason': 'SAFETY'},
        ],
      }));
      await expectLater(
          translator.translate(lines, zh),
          throwsA(isA<TranslationException>()
              .having((e) => e.failure, 'failure', TranslationFailure.refused)));
    });

    test('model list drops the "models/" prefix', () async {
      http.text('generativelanguage.googleapis.com/v1beta/models?', jsonEncode({
        'models': [
          {'name': 'models/gemini-x'},
        ],
      }));
      expect(await translator.listModels(), ['gemini-x']);
    });
  });

  group('Google Translate', () {
    test('one request per line, results in order', () async {
      http.on('translate.googleapis.com/translate_a/single', (request) {
        final q = request.uri.queryParameters;
        expect(q['client'], 'gtx');
        expect(q['sl'], 'auto');
        expect(q['tl'], 'zh-CN');
        return FakeResponse(jsonEncode([
          [
            ['译:${q['q']}', q['q'], null, null, 10],
          ],
          null,
          'en',
        ]));
      });
      final before = http.requests.length;
      final result = await Translator(provider(TranslatorKind.google))
          .translate([...lines, 'third', 'fourth', 'fifth'], zh);
      expect(result, [
        '译:WHAT ARE YOU DOING HERE?',
        '译:LATER THAT DAY',
        '译:third',
        '译:fourth',
        '译:fifth',
      ]);
      expect(http.requests.length - before, 5);
    });

    test('a text of several sentences is joined', () {
      expect(
          Translator.parseGoogle([
            [
              ['你好。', 'Hello. ', null],
              ['再见。', 'Bye.', null],
            ],
            null,
            'en',
          ]),
          '你好。再见。');
      expect(() => Translator.parseGoogle({'error': 1}),
          throwsA(isA<TranslationException>()));
    });
  });

  group('reading a model answer', () {
    test('plain, fenced, wrapped in prose, bare array', () {
      const expected = ['甲', '乙'];
      expect(Translator.parseTranslations('{"translations":["甲","乙"]}', 2),
          expected);
      expect(
          Translator.parseTranslations(
              '```json\n{"translations": ["甲", "乙"]}\n```', 2),
          expected);
      expect(
          Translator.parseTranslations(
              '好的，译文如下：{"translations": [" 甲 ", "乙"]} 希望有帮助', 2),
          expected);
      expect(Translator.parseTranslations('["甲","乙"]', 2), expected);
      expect(Translator.parseTranslations('{"result":["甲","乙"]}', 2), expected);
    });

    test('a wrong number of lines is rejected, never shifted', () {
      expect(
          () => Translator.parseTranslations('{"translations":["甲"]}', 2),
          throwsA(isA<TranslationException>()
              .having((e) => e.failure, 'failure', TranslationFailure.badAnswer)
              .having((e) => e.message, 'message', contains('sent 2'))));
      expect(() => Translator.parseTranslations('抱歉，我无法翻译。', 2),
          throwsA(isA<TranslationException>()));
    });
  });

  group('errors', () {
    Future<TranslationException> failWith(int status, String body) async {
      http.on('errors.example/v1/chat/completions',
          (_) => FakeResponse(body, status: status));
      try {
        await Translator(
                provider(TranslatorKind.openai, url: 'https://errors.example/v1'))
            .translate(lines, zh);
      } on TranslationException catch (e) {
        return e;
      }
      fail('no error');
    }

    test('status codes are told apart and the service message is kept',
        () async {
      var e = await failWith(401, '{"error":{"message":"Incorrect API key"}}');
      expect(e.failure, TranslationFailure.unauthorized);
      expect(e.message, 'HTTP 401: Incorrect API key');
      e = await failWith(404, '{"error":{"message":"model not found"}}');
      expect(e.failure, TranslationFailure.notFound);
      e = await failWith(429, '{"message":"slow down"}');
      expect(e.failure, TranslationFailure.rateLimited);
      expect(e.message, 'HTTP 429: slow down');
      e = await failWith(500, 'upstream exploded');
      expect(e.failure, TranslationFailure.other);
      expect(e.message, contains('upstream exploded'));
    });
  });

  test('providers survive a round trip through settings', () {
    final original = provider(TranslatorKind.gemini, url: 'https://x.example');
    final restored = TranslatorProvider.fromJson(
        jsonDecode(jsonEncode(original.toJson())))!;
    expect(restored.toJson(), original.toJson());
    expect(restored.kind, TranslatorKind.gemini);
    expect(TranslatorProvider.fromJson({'name': 'no id'}), isNull);
    // An unknown kind from a newer version falls back to the common format.
    expect(TranslatorProvider.fromJson({'id': 'a', 'kind': 'future'})!.kind,
        TranslatorKind.openai);
  });

  test('what each kind needs before it can be used', () {
    expect(provider(TranslatorKind.google, key: '', model: '').isUsable, isTrue);
    expect(provider(TranslatorKind.openai, url: '', model: 'm').isUsable,
        isFalse);
    expect(
        provider(TranslatorKind.openai, url: 'http://h/v1', key: '').isUsable,
        isTrue);
    expect(provider(TranslatorKind.anthropic, key: '').isUsable, isFalse);
    expect(provider(TranslatorKind.gemini, model: '').isUsable, isFalse);
    for (final preset in translatorPresets) {
      expect(preset.name, isNotEmpty);
    }
  });

  group('multi-page format, legacy prompt, truncation, and Retry-After', () {
    test('translatePages sends names/previous only when non-empty and parses names',
        () async {
      http.text('batch.example/v1/chat/completions', jsonEncode({
        'choices': [
          {
            'finish_reason': 'stop',
            'message': {
              'content': jsonEncode({
                'pages': [
                  ['你好', '再见'],
                  ['走吧'],
                ],
                'names': {'Taro': '太郎'},
              }),
            },
          },
        ],
      }));

      final t = Translator(
          provider(TranslatorKind.openai, url: 'https://batch.example/v1'));
      final ans1 = await t.translatePages(
        [
          ['Hello', 'Bye'],
          ['Go'],
        ],
        zh,
        names: const {'Hanako': '花子'},
        previous: const [('Prev', '上文')],
      );
      expect(ans1.pages, [
        ['你好', '再见'],
        ['走吧'],
      ]);
      expect(ans1.names, {'Taro': '太郎'});
      final sent1 = jsonDecode(
          (body()['messages'] as List)[1]['content'] as String) as Map;
      expect(sent1, {
        'names': {'Hanako': '花子'},
        'previous': [
          ['Prev', '上文'],
        ],
        'pages': [
          ['Hello', 'Bye'],
          ['Go'],
        ],
      });

      // Empty names/previous are omitted.
      await t.translatePages(
        [
          ['Hello', 'Bye'],
          ['Go'],
        ],
        zh,
      );
      final sent2 = jsonDecode(
          (body()['messages'] as List)[1]['content'] as String) as Map;
      expect(sent2.keys, ['pages']);
    });

    test('legacy custom prompt flattens into lines and returns all-null on mismatch',
        () async {
      http.text('legacy.example/v1/chat/completions', jsonEncode({
        'choices': [
          {
            'message': {
              'content': jsonEncode({
                'translations': ['一', '二', '三'],
              }),
            },
          },
        ],
      }));
      final t = Translator(
        provider(TranslatorKind.openai, url: 'https://legacy.example/v1'),
        systemPrompt: 'Translate {"lines":[...]} into {"translations":[...]}',
      );
      final ok = await t.translatePages(
        [
          ['a', 'b'],
          ['c'],
        ],
        zh,
        names: const {'Ignored': '忽略'},
        previous: const [('x', 'y')],
      );
      expect(ok.pages, [
        ['一', '二'],
        ['三'],
      ]);
      expect(ok.names, isEmpty);
      final sent = jsonDecode(
          (body()['messages'] as List)[1]['content'] as String) as Map;
      expect(sent, {'lines': ['a', 'b', 'c']});

      // Total count mismatch on multi-page -> all null for caller to split.
      final bad = await t.translatePages(
        [
          ['a', 'b'],
          ['c', 'd'],
        ],
        zh,
      );
      expect(bad.pages, [null, null]);
    });

    test('saved legacy built-in prompt is treated as uncustomized', () {
      final dir = Directory.systemTemp.createTempSync('pica_legacy_prompt');
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = File('${dir.path}/settings.json');
      file.writeAsStringSync(jsonEncode({
        'prompt': legacyBuiltInTranslationPrompt,
      }));
      final settings = TranslationSettings(file);
      expect(settings.customPrompt, isEmpty);
      expect(settings.prompt, builtInTranslationPrompt);
      expect(settings.promptSupportsPages, isTrue);

      settings.setPrompt(legacyBuiltInTranslationPrompt);
      expect(settings.customPrompt, isEmpty);
    });

    test('parsePagesAnswer is lenient and marks only mismatched pages null', () {
      // Single page shorthand forms.
      expect(
        Translator.parsePagesAnswer('{"translations":["甲","乙"]}', [2]).pages,
        [
          ['甲', '乙'],
        ],
      );
      expect(
        Translator.parsePagesAnswer('{"pages":["甲", 2]}', [2]).pages,
        [
          ['甲', '2'],
        ],
      );
      expect(
        Translator.parsePagesAnswer('["甲","乙"]', [2]).pages,
        [
          ['甲', '乙'],
        ],
      );
      // Fenced JSON with surrounding prose + malformed names ignored.
      final ans = Translator.parsePagesAnswer(
        'Here you go [note]:\n```json\n{"pages":[["甲","乙"],["丙"]],"names":["not","a","map"]}\n```',
        [2, 2],
      );
      expect(ans.pages, [
        ['甲', '乙'],
        null,
      ]);
      expect(ans.names, isEmpty);
    });

    test('truncated answers throw badAnswer for OpenAI, Claude, and Gemini',
        () async {
      http.text('trunc.example/v1/chat/completions', jsonEncode({
        'choices': [
          {
            'finish_reason': 'length',
            'message': {'content': '{"pages":[["甲"]]}'},
          },
        ],
      }));
      await expectLater(
        Translator(provider(TranslatorKind.openai,
                url: 'https://trunc.example/v1'))
            .translatePages([['a']], zh),
        throwsA(isA<TranslationException>()
            .having((e) => e.failure, 'failure', TranslationFailure.badAnswer)),
      );

      http.text('trunc-claude.example/v1/messages', jsonEncode({
        'stop_reason': 'max_tokens',
        'content': [
          {'type': 'text', 'text': '{"pages":[["甲"]]}'},
        ],
      }));
      await expectLater(
        Translator(provider(TranslatorKind.anthropic,
                url: 'https://trunc-claude.example'))
            .translatePages([['a']], zh),
        throwsA(isA<TranslationException>()
            .having((e) => e.failure, 'failure', TranslationFailure.badAnswer)),
      );

      http.text('trunc-gem.example/v1beta/models/m1:generateContent', jsonEncode({
        'candidates': [
          {
            'finishReason': 'MAX_TOKENS',
            'content': {
              'parts': [
                {'text': '{"pages":[["甲"]]}'},
              ],
            },
          },
        ],
      }));
      await expectLater(
        Translator(provider(TranslatorKind.gemini,
                url: 'https://trunc-gem.example'))
            .translatePages([['a']], zh),
        throwsA(isA<TranslationException>()
            .having((e) => e.failure, 'failure', TranslationFailure.badAnswer)),
      );
    });

    test('Retry-After parsing and HTTP retryability', () async {
      final now = DateTime.utc(2026, 6, 1, 12, 0, 0);
      expect(Translator.parseRetryAfter('15', now: now),
          const Duration(seconds: 15));
      expect(Translator.parseRetryAfter('0', now: now), Duration.zero);
      expect(Translator.parseRetryAfter('-5', now: now), isNull);
      expect(Translator.parseRetryAfter('not-a-date', now: now), isNull);
      expect(
        Translator.parseRetryAfter('Mon, 01 Jun 2026 12:00:30 GMT', now: now),
        const Duration(seconds: 30),
      );
      expect(
        Translator.parseRetryAfter('Mon, 01 Jun 2026 11:59:00 GMT', now: now),
        isNull,
      );

      http.on(
        'rl.example/v1/chat/completions',
        (_) => FakeResponse('slow down',
            status: 429, headers: {'Retry-After': '42'}),
      );
      await expectLater(
        Translator(
                provider(TranslatorKind.openai, url: 'https://rl.example/v1'))
            .translatePages([['a']], zh),
        throwsA(isA<TranslationException>()
            .having((e) => e.status, 'status', 429)
            .having((e) => e.retryAfter, 'retryAfter',
                const Duration(seconds: 42))
            .having((e) => e.isRetryable, 'isRetryable', isFalse)),
      );

      expect(
          TranslationException(TranslationFailure.other, 'net').isRetryable,
          isTrue);
      expect(
          TranslationException(TranslationFailure.other, '408', status: 408)
              .isRetryable,
          isTrue);
      expect(
          TranslationException(TranslationFailure.other, '502', status: 502)
              .isRetryable,
          isTrue);
      expect(
          TranslationException(TranslationFailure.other, '400', status: 400)
              .isRetryable,
          isFalse);
      expect(
          TranslationException(TranslationFailure.notFound, '404', status: 404)
              .isRetryable,
          isFalse);
    });

    test('Google translatePages translates page by page and ignores names',
        () async {
      http.on('translate.googleapis.com/translate_a/single', (request) {
        final q = request.uri.queryParameters['q'];
        return FakeResponse(jsonEncode([
          [
            ['G:$q', q, null, null, 10],
          ],
          null,
          'en',
        ]));
      });
      final ans = await Translator(provider(TranslatorKind.google))
          .translatePages(
        [
          ['a', 'b'],
          ['c'],
        ],
        zh,
        names: const {'a': 'ignored'},
        previous: const [('x', 'y')],
      );
      expect(ans.pages, [
        ['G:a', 'G:b'],
        ['G:c'],
      ]);
      expect(ans.names, isEmpty);
    });
  });
}
