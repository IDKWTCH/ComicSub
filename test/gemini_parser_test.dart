import 'dart:convert';
import 'dart:math';

import 'package:comicsub/models/comic_models.dart';
import 'package:comicsub/services/gemini_translation_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

ComicBubble _bubble(
  String id,
  String text, {
  int pageIndex = 0,
  int order = 0,
  BubbleType type = BubbleType.speechBubble,
}) {
  return ComicBubble(
    id: id,
    pageIndex: pageIndex,
    readingOrder: order,
    rect: const NormalizedRect(left: 0.1, top: 0.1, width: 0.2, height: 0.1),
    type: type,
    confidence: 0.9,
    originalText: text,
  );
}

void main() {
  group('GeminiTranslationService.parseStrictOrTolerantJson', () {
    test('parses clean strict JSON object', () {
      const raw = '{"p0_b0": "صبر کن!", "p0_b1": "کجا می‌روی؟"}';
      final result = GeminiTranslationService.parseStrictOrTolerantJson(
        rawResponse: raw,
        expectedIds: {'p0_b0', 'p0_b1'},
      );

      expect(result.translations['p0_b0'], equals('صبر کن!'));
      expect(result.translations['p0_b1'], equals('کجا می‌روی؟'));
      expect(result.missingIds, isEmpty);
      expect(result.invalidIds, isEmpty);
    });

    test('strips Markdown ```json fences and surrounding prose', () {
      const raw = '''
Here is the Persian translation:
```json
{
  "p0_b0": "نمی\u200Cتونم باور کنم!",
  "p0_b1": "اینجا چه خبره؟"
}
```
Hope this helps!
''';
      final result = GeminiTranslationService.parseStrictOrTolerantJson(
        rawResponse: raw,
        expectedIds: {'p0_b0', 'p0_b1'},
      );

      expect(result.translations['p0_b0'], equals('نمی\u200Cتونم باور کنم!'));
      expect(result.translations['p0_b1'], equals('اینجا چه خبره؟'));
      expect(result.missingIds, isEmpty);
    });

    test('handles partial responses and unknown IDs gracefully without throwing', () {
      const raw = '{"p0_b0": "درسته!", "hallucinated_id": "اضافی"}';
      final result = GeminiTranslationService.parseStrictOrTolerantJson(
        rawResponse: raw,
        expectedIds: {'p0_b0', 'p0_b1', 'p0_b2'},
      );

      expect(result.translations.length, equals(1));
      expect(result.translations['p0_b0'], equals('درسته!'));
      expect(result.missingIds, containsAll(['p0_b1', 'p0_b2']));
      expect(result.invalidIds, equals(['hallucinated_id']));
    });

    test('handles malformed non-JSON text safely by marking all IDs missing', () {
      final result = GeminiTranslationService.parseStrictOrTolerantJson(
        rawResponse: 'Sorry, I cannot comply right now.',
        expectedIds: {'p0_b0', 'p0_b1'},
      );

      expect(result.translations, isEmpty);
      expect(result.missingIds, containsAll(['p0_b0', 'p0_b1']));
    });

    test('splits chapter into quota-friendly batches (default 32 bubbles)', () {
      final smallBatch = List.generate(
        20,
        (i) => _bubble('p0_b$i', 'Hello world $i', order: i),
      );
      expect(GeminiTranslationService.buildBatches(smallBatch).length, equals(1));

      final chapter = List.generate(
        70,
        (i) => _bubble(
          'p${i ~/ 5}_b${i % 5}',
          'Dialogue line number $i.',
          pageIndex: i ~/ 5,
          order: i % 5,
        ),
      );
      // Default maxItems = 32 -> 70 bubbles split into 3 batches (32, 32, 6).
      expect(GeminiTranslationService.buildBatches(chapter).length, equals(3));
    });

    test('builds compact token-lean wire payload with [en, fa] context tail', () {
      final batch = [
        _bubble('p1_b0', 'Follow me!', pageIndex: 1, type: BubbleType.narrationBox),
      ];
      final body = GeminiTranslationService.buildRequestBody(
        batch,
        previousContext: const [
          ['Stay back!', 'عقب وایسا!'],
        ],
      );
      final userText =
          ((body['contents'] as List).first as Map)['parts'][0]['text'] as String;
      expect(userText, contains('Context(do not output):'));
      expect(userText, contains('عقب وایسا!'));
      expect(userText, contains('"i":"p1_b0"'));
      expect(userText, contains('"t":"n"'));
      expect(userText, contains('"x":"Follow me!"'));
    });
  });

  group('Quota & rate-limit optimizations', () {
    test('prepareTranslationPlan skips noise and deduplicates repeated lines', () {
      final bubbles = [
        _bubble('p0_b0', '...'),
        _bubble('p0_b1', '?!', order: 1),
        _bubble('p0_b2', '123', order: 2),
        _bubble('p0_b3', 'HUH?!', order: 3),
        _bubble('p0_b4', '  huh?!  ', pageIndex: 1, order: 0),
        _bubble('p0_b5', 'Wait for me!', pageIndex: 1, order: 1),
        _bubble('p0_b6', 'HUH?!', pageIndex: 2, order: 0),
      ];

      final plan = GeminiTranslationService.prepareTranslationPlan(bubbles);
      expect(plan.noiseSavedCount, equals(3));
      expect(plan.duplicateSavedCount, equals(2));
      expect(plan.totalSavedLocally, equals(5));
      expect(plan.toTranslate.map((b) => b.id).toList(), equals(['p0_b3', 'p0_b5']));
      expect(plan.duplicateGroups['p0_b3'], equals(['p0_b3', 'p0_b4', 'p0_b6']));
      expect(plan.localResolved['p0_b0'], equals('...'));
    });

    test('parses Retry-After header, JSON retryDelay, and text fallback', () {
      expect(
        GeminiTranslationService.parseRetryDelaySeconds(
          headers: {'Retry-After': '18'},
        ),
        equals(18),
      );
      expect(
        GeminiTranslationService.parseRetryDelaySeconds(
          body: jsonEncode({
            'error': {
              'details': [
                {'retryDelay': '27.4s'},
              ],
            },
          }),
        ),
        equals(28),
      );
      expect(
        GeminiTranslationService.parseRetryDelaySeconds(
          body: 'Quota exceeded. Please retry in 14.2s.',
        ),
        equals(15),
      );
      expect(
        GeminiTranslationService.isDailyQuotaExhausted(
          'Quota exceeded for metric: GenerateRequestsPerDayPerProject',
        ),
        isTrue,
      );
    });

    test('translateChapter fans out duplicates, persists batches, and recovers from 429', () async {
      var callCount = 0;
      final savedSnapshots = <Map<String, String>>[];
      final countdownTicks = <int>[];

      final mockClient = MockClient((request) async {
        callCount++;
        if (callCount == 1) {
          return http.Response(
            jsonEncode({
              'error': {
                'message': 'Rate limit exceeded',
                'details': [
                  {'retryDelay': '2s'},
                ],
              },
            }),
            429,
          );
        }
        return http.Response(
          jsonEncode({
            'candidates': [
              {
                'content': {
                  'parts': [
                    {
                      'text': jsonEncode({
                        'p0_b1': 'ها؟!',
                        'p0_b2': 'صبر کن!',
                      }),
                    },
                  ],
                },
              },
            ],
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      });

      final service = GeminiTranslationService(
        client: mockClient,
        sleepFn: (_) async {},
        random: Random(0),
      );

      final result = await service.translateChapter(
        apiKey: 'AIza-test-key',
        bubbles: [
          _bubble('p0_b0', '...'),
          _bubble('p0_b1', 'HUH?!', order: 1),
          _bubble('p0_b2', 'Wait!', order: 2),
          _bubble('p1_b0', 'huh?!', pageIndex: 1, order: 0),
        ],
        batchDelay: Duration.zero,
        onBatchTranslated: (batchMap, _) {
          savedSnapshots.add(Map.of(batchMap));
        },
        onRateLimitWait: (sec, _, _) {
          countdownTicks.add(sec);
        },
      );

      expect(callCount, equals(2));
      expect(countdownTicks, isNotEmpty);
      expect(result.cancelled, isFalse);
      expect(result.failedIds, isEmpty);
      expect(result.savedLocallyCount, equals(2)); // "..." + duplicate "huh?!"
      expect(result.translations['p0_b0'], equals('...'));
      expect(result.translations['p0_b1'], equals('ها؟!'));
      expect(result.translations['p1_b0'], equals('ها؟!'));
      expect(result.translations['p0_b2'], equals('صبر کن!'));
      expect(savedSnapshots.length, equals(2)); // noise snapshot + API batch snapshot
    });

    test('translateChapter fast-fails on daily quota exhaustion without waiting', () async {
      var callCount = 0;
      var slept = false;
      final savedIds = <String>{};

      final mockClient = MockClient((request) async {
        callCount++;
        if (callCount == 1) {
          return http.Response(
            jsonEncode({
              'candidates': [
                {
                  'content': {
                    'parts': [
                      {'text': '{"p0_b0":"سلام!"}'},
                    ],
                  },
                },
              ],
            }),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        return http.Response(
          jsonEncode({
            'error': {
              'message': 'GenerateRequestsPerDayPerProjectPerModel limit exceeded',
            },
          }),
          429,
        );
      });

      final service = GeminiTranslationService(
        client: mockClient,
        sleepFn: (_) async => slept = true,
      );

      await expectLater(
        service.translateChapter(
          apiKey: 'AIza-test-key',
          bubbles: [
            _bubble('p0_b0', 'Hello!'),
            _bubble('p1_b0', 'Goodbye!', pageIndex: 1),
          ],
          maxBubblesPerBatch: 1,
          batchDelay: Duration.zero,
          onBatchTranslated: (map, _) => savedIds.addAll(map.keys),
        ),
        throwsA(
          isA<TranslationException>().having((e) => e.isDailyQuota, 'isDailyQuota', isTrue),
        ),
      );

      expect(slept, isFalse);
      expect(savedIds, contains('p0_b0'));
    });

    test('AppSettings serializes translationPacing cleanly', () {
      const settings = AppSettings(
        translationPacing: TranslationPacingPreset.safeFree,
      );
      final decoded = AppSettings.fromJson(settings.toJson());
      expect(decoded.translationPacing, equals(TranslationPacingPreset.safeFree));
    });
  });
}
