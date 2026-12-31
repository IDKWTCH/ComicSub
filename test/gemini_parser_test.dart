import 'package:comicsub/models/comic_models.dart';
import 'package:comicsub/services/gemini_translation_service.dart';
import 'package:flutter_test/flutter_test.dart';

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

    test('splits chapter into focused micro-batches for Flash-Lite accuracy', () {
      final smallBatch = List.generate(
        10,
        (i) => ComicBubble(
          id: 'p0_b$i',
          pageIndex: 0,
          rect: const NormalizedRect(left: 0.1, top: 0.1, width: 0.2, height: 0.1),
          type: BubbleType.speechBubble,
          confidence: 0.9,
          originalText: 'Hello world $i',
        ),
      );
      expect(GeminiTranslationService.buildBatches(smallBatch).length, equals(1));

      final chapter = List.generate(
        40,
        (i) => ComicBubble(
          id: 'p${i ~/ 5}_b${i % 5}',
          pageIndex: i ~/ 5,
          rect: const NormalizedRect(left: 0.1, top: 0.1, width: 0.2, height: 0.1),
          type: BubbleType.speechBubble,
          confidence: 0.9,
          originalText: 'Dialogue line number $i.',
        ),
      );
      // Default maxItems = 18 -> 40 bubbles split into 3 focused micro-batches.
      expect(GeminiTranslationService.buildBatches(chapter).length, equals(3));
    });

    test('includes read-only previous_context tail in subsequent batch payloads', () {
      const batch = [
        ComicBubble(
          id: 'p1_b0',
          pageIndex: 1,
          rect: NormalizedRect(left: 0.1, top: 0.1, width: 0.2, height: 0.1),
          type: BubbleType.speechBubble,
          confidence: 0.9,
          originalText: 'Follow me!',
        ),
      ];
      final body = GeminiTranslationService.buildRequestBody(
        batch,
        previousContext: const [
          {'en': 'Stay back!', 'fa': 'عقب وایسا!'},
        ],
      );
      final userText =
          ((body['contents'] as List).first as Map)['parts'][0]['text'] as String;
      expect(userText, contains('Read-only previous context'));
      expect(userText, contains('عقب وایسا!'));
      expect(userText, contains('Follow me!'));
    });
  });
}
