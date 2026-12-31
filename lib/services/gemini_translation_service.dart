import 'dart:convert';

import 'package:http/http.dart' as http;

import '../core/constants.dart';
import '../models/comic_models.dart';

/// Structured exception for Gemini translation errors (never embeds API keys).
class TranslationException implements Exception {
  const TranslationException(this.messageFa, {this.statusCode});
  final String messageFa;
  final int? statusCode;

  @override
  String toString() =>
      statusCode == null ? messageFa : '$messageFa (HTTP $statusCode)';
}

/// Result of parsing a Gemini JSON translation response.
class ParsedTranslationBatch {
  const ParsedTranslationBatch({
    required this.translations,
    required this.missingIds,
    required this.invalidIds,
  });

  final Map<String, String> translations;
  final List<String> missingIds;
  final List<String> invalidIds;
}

/// Whole-chapter English → Persian translation service using the Gemini API.
///
/// PRIVACY GUARANTEE:
/// Only extracted English text strings (`id`, `page`, `order`, `type`, `text`)
/// are transmitted over HTTPS with the user's personal API key in the
/// `x-goog-api-key` header. **Zero comic images or page bytes ever leave the device.**
class GeminiTranslationService {
  GeminiTranslationService({http.Client? client})
      : _client = client ?? http.Client();

  final http.Client _client;

  static const String systemInstruction = '''
You are a seasoned Iranian comic-book & manga localization writer (مترجم و دیالوگ‌نویس حرفه‌ای کمیک و مانگا به فارسی روان).
Translate the chapter's JSON array of English bubbles into natural, living, everyday Iranian Persian that sounds like real characters talking — NEVER literal, stiff, textbook, or robotic translationese.

Voice & Anti-Robotic Rules:
1. Translate MEANING, emotion, attitude, and subtext — not word-for-word English syntax.
2. For `speech_bubble` and `thought_bubble`: write genuine spoken Iranian Persian (محاوره‌ای طبیعی).
   - Use natural contractions and spoken forms: «می‌خوام»، «نمی‌دونم»، «داره»، «یه»، «چرا اینجوری می‌کنی؟»، «ولش کن»، «دمت گرم»، «مگه دیوونه شدی؟».
   - NEVER use stiff/robotic literalisms like: «این دیوانه‌کننده است»، «تو نباید این کار را انجام دهی»، «آیا حالت خوب است؟»، «من نمی‌توانم این را باور کنم»، «وای خدای من» (unless ironic), «آن مرد»، or redundant «من/تو/او» pronouns on every line!
   - Drop obvious subject pronouns just like real Persian speech.
3. For `narration_box` / captions: write crisp, atmospheric, cinematic Persian narration (روان و خواندنی، نه خشک و اداری).
4. Match each character's personality, age, anger, humor, slang, and politeness level (تو vs شما) consistently across the whole chapter. Keep proper names consistent.
5. Keep lines short and punchy so they fit comfortably inside speech bubbles without feeling cramped.
6. Always use proper Persian letters (`ی` and `ک`, never Arabic `ي`/`ك`) and standard half-spaces (ZWNJ / نیم‌فاصله, U+200C) in verbs and plurals (`می‌رم`, `نمی‌شه`, `کتاب‌ها`, `خونه‌ها`).
7. Avoid adding explanations, translator notes, or markdown. Return ONLY a valid JSON object mapping each bubble `id` to its Persian string.

Style examples (English -> Natural Comic Persian):
- "Are you out of your mind?!" -> "مگه عقلت رو از دست دادی؟!" (NOT: "آیا تو از ذهنت خارج شده‌ای؟!")
- "I can't believe you actually pulled that off." -> "باورم نمی‌شه واقعاً از پسش بر اومدی!" (NOT: "من نمی‌توانم باور کنم که تو واقعاً آن را انجام دادی.")
- "Hold on, let me handle this." -> "وایسا، این یکی با خودم." (NOT: "صبر کن، اجازه بده من این را مدیریت کنم.")
- "What the hell is going on here?" -> "اینجا دیگه چه خبره؟!" (NOT: "چه جهنمی اینجا در حال اتفاق افتادن است؟")
- "You okay?" -> "خوبی؟" (NOT: "آیا حالت خوب است؟")
- "It was the longest night of his life." (narration) -> "طولانی‌ترین شب عمرش بود."

Output JSON example:
{"p0_b0": "وایسا، این یکی با خودم.", "p0_b1": "اینجا دیگه چه خبره؟!"}
''';

  /// Translates all bubbles with non-empty English text in a chapter using the
  /// minimum number of structured HTTPS requests (single request per chapter
  /// unless it exceeds safe character/bubble limits).
  Future<({Map<String, String> translations, List<String> failedIds})>
      translateChapter({
    required String apiKey,
    required List<ComicBubble> bubbles,
    String model = AppConstants.defaultGeminiModel,
    void Function(int completedBatches, int totalBatches)? onProgress,
  }) async {
    final trimmedKey = apiKey.trim();
    if (trimmedKey.isEmpty) {
      throw const TranslationException(
        'کلید API جمینی تنظیم نشده است. لطفاً ابتدا کلید خود را در تنظیمات وارد کنید.',
      );
    }

    final translatable = bubbles
        .where((b) => b.originalText.trim().isNotEmpty)
        .toList()
      ..sort((a, b) {
        final pageCmp = a.pageIndex.compareTo(b.pageIndex);
        if (pageCmp != 0) return pageCmp;
        return a.readingOrder.compareTo(b.readingOrder);
      });

    if (translatable.isEmpty) {
      return (translations: const <String, String>{}, failedIds: const <String>[]);
    }

    final batches = buildBatches(translatable);
    final allTranslations = <String, String>{};
    final failedIds = <String>[];

    for (var i = 0; i < batches.length; i++) {
      final batch = batches[i];
      final expectedIds = batch.map((b) => b.id).toSet();

      try {
        final rawText = await _sendBatchRequest(
          apiKey: trimmedKey,
          model: model,
          batch: batch,
        );
        final parsed = parseStrictOrTolerantJson(
          rawResponse: rawText,
          expectedIds: expectedIds,
        );
        allTranslations.addAll(parsed.translations);
        failedIds.addAll(parsed.missingIds);
      } on TranslationException {
        failedIds.addAll(expectedIds);
        rethrow;
      } catch (_) {
        failedIds.addAll(expectedIds);
      } finally {
        onProgress?.call(i + 1, batches.length);
      }
    }

    return (translations: allTranslations, failedIds: failedIds);
  }

  /// Splits bubbles into token-safe batches (usually 1 batch for a whole chapter).
  static List<List<ComicBubble>> buildBatches(
    List<ComicBubble> bubbles, {
    int maxChars = AppConstants.geminiMaxCharsPerBatch,
    int maxItems = AppConstants.geminiMaxBubblesPerBatch,
  }) {
    final batches = <List<ComicBubble>>[];
    var current = <ComicBubble>[];
    var currentChars = 0;

    for (final bubble in bubbles) {
      final estimated = bubble.originalText.length + 64;
      final wouldOverflow = current.isNotEmpty &&
          (currentChars + estimated > maxChars || current.length >= maxItems);
      if (wouldOverflow) {
        batches.add(current);
        current = <ComicBubble>[];
        currentChars = 0;
      }
      current.add(bubble);
      currentChars += estimated;
    }

    if (current.isNotEmpty) {
      batches.add(current);
    }
    return batches;
  }

  /// Builds the strict text-only JSON payload sent to Gemini.
  static Map<String, dynamic> buildRequestBody(List<ComicBubble> batch) {
    final entries = batch
        .map(
          (b) => {
            'id': b.id,
            'page': b.pageIndex + 1,
            'order': b.readingOrder + 1,
            'type': b.type.id,
            'text': b.originalText.trim(),
          },
        )
        .toList();

    return {
      'system_instruction': {
        'parts': [
          {'text': systemInstruction},
        ],
      },
      'contents': [
        {
          'role': 'user',
          'parts': [
            {
              'text':
                  'Localize these comic chapter bubbles into natural, non-robotic Iranian Persian JSON:\n${jsonEncode(entries)}',
            },
          ],
        },
      ],
      'generationConfig': {
        'responseMimeType': 'application/json',
      },
    };
  }

  /// Tolerant parser that strips Markdown code fences (```json ... ```),
  /// handles extra wrapper prose, validates bubble IDs, and returns partial
  /// successes without throwing on incomplete responses.
  static ParsedTranslationBatch parseStrictOrTolerantJson({
    required String rawResponse,
    required Set<String> expectedIds,
  }) {
    var cleaned = rawResponse.trim();

    // Strip ```json ... ``` or ``` ... ``` markdown fences.
    final fenceMatch = RegExp(
      r'```(?:json)?\s*([\s\S]*?)\s*```',
      caseSensitive: false,
    ).firstMatch(cleaned);
    if (fenceMatch != null && fenceMatch.group(1) != null) {
      cleaned = fenceMatch.group(1)!.trim();
    }

    // Extract outermost JSON object if extra commentary slipped in.
    final firstBrace = cleaned.indexOf('{');
    final lastBrace = cleaned.lastIndexOf('}');
    if (firstBrace != -1 && lastBrace > firstBrace) {
      cleaned = cleaned.substring(firstBrace, lastBrace + 1);
    }

    final translations = <String, String>{};
    final invalidIds = <String>[];

    dynamic decoded;
    try {
      decoded = jsonDecode(cleaned);
    } on FormatException {
      return ParsedTranslationBatch(
        translations: const {},
        missingIds: expectedIds.toList(),
        invalidIds: const [],
      );
    }

    if (decoded is Map<String, dynamic>) {
      // Support both flat {"id": "text"} and accidental {"translations": {...}}.
      final map = decoded['translations'] is Map<String, dynamic>
          ? decoded['translations'] as Map<String, dynamic>
          : decoded;
      for (final entry in map.entries) {
        final id = entry.key.trim();
        final value = entry.value;
        if (!expectedIds.contains(id)) {
          invalidIds.add(id);
          continue;
        }
        if (value is String && value.trim().isNotEmpty) {
          translations[id] = value.trim();
        }
      }
    } else if (decoded is List<dynamic>) {
      // Tolerate [{"id": "...", "text": "..."}] shape too.
      for (final item in decoded) {
        if (item is! Map) continue;
        final id = item['id']?.toString().trim() ?? '';
        final text = (item['translation'] ?? item['text'] ?? item['fa'])
            ?.toString()
            .trim();
        if (!expectedIds.contains(id)) {
          if (id.isNotEmpty) invalidIds.add(id);
          continue;
        }
        if (text != null && text.isNotEmpty) {
          translations[id] = text;
        }
      }
    }

    final missingIds = expectedIds
        .where((id) => !translations.containsKey(id))
        .toList();

    return ParsedTranslationBatch(
      translations: translations,
      missingIds: missingIds,
      invalidIds: invalidIds,
    );
  }

  Future<String> _sendBatchRequest({
    required String apiKey,
    required String model,
    required List<ComicBubble> batch,
  }) async {
    final safeModel = model.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '');
    final uri = Uri.https(
      AppConstants.geminiApiHost,
      '/v1beta/models/$safeModel:generateContent',
    );

    final response = await _client
        .post(
          uri,
          headers: {
            'Content-Type': 'application/json; charset=utf-8',
            'x-goog-api-key': apiKey,
          },
          body: jsonEncode(buildRequestBody(batch)),
        )
        .timeout(AppConstants.geminiTimeout);

    if (response.statusCode == 401 || response.statusCode == 403) {
      throw TranslationException(
        'کلید API جمینی نامعتبر است یا دسترسی لازم را ندارد.',
        statusCode: response.statusCode,
      );
    }
    if (response.statusCode == 429) {
      throw TranslationException(
        'محدودیت تعداد درخواست Gemini (Rate Limit). چند لحظه صبر کنید و دوباره تلاش کنید.',
        statusCode: response.statusCode,
      );
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw TranslationException(
        'خطا در دریافت پاسخ از Gemini API.',
        statusCode: response.statusCode,
      );
    }

    final jsonMap = jsonDecode(utf8.decode(response.bodyBytes));
    if (jsonMap is! Map<String, dynamic>) {
      throw const TranslationException('ساختار پاسخ Gemini نامعتبر است.');
    }

    final candidates = jsonMap['candidates'] as List<dynamic>? ?? const [];
    if (candidates.isEmpty) {
      throw const TranslationException('پاسخی از Gemini برگردانده نشد.');
    }

    final content =
        (candidates.first as Map<String, dynamic>)['content'] as Map<String, dynamic>?;
    final parts = content?['parts'] as List<dynamic>? ?? const [];
    final text = parts
        .whereType<Map<String, dynamic>>()
        .map((part) => part['text']?.toString() ?? '')
        .join('\n')
        .trim();

    if (text.isEmpty) {
      throw const TranslationException('متن ترجمه در پاسخ Gemini خالی بود.');
    }
    return text;
  }

  void dispose() {
    _client.close();
  }
}
