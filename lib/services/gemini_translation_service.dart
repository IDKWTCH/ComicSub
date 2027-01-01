import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:http/http.dart' as http;

import '../core/constants.dart';
import '../models/comic_models.dart';

/// Structured exception for Gemini translation errors (never embeds API keys).
class TranslationException implements Exception {
  const TranslationException(
    this.messageFa, {
    this.statusCode,
    this.isDailyQuota = false,
  });

  final String messageFa;
  final int? statusCode;
  final bool isDailyQuota;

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

/// Pre-flight translation plan after skipping noise and deduplicating repeats.
class TranslationPlan {
  const TranslationPlan({
    required this.toTranslate,
    required this.duplicateGroups,
    required this.localResolved,
    required this.duplicateSavedCount,
    required this.noiseSavedCount,
  });

  /// Unique bubbles that actually need a Gemini API call.
  final List<ComicBubble> toTranslate;

  /// Maps representative bubble ID → all bubble IDs sharing the exact same text.
  final Map<String, List<String>> duplicateGroups;

  /// Non-translatable bubbles (pure punctuation/numbers) resolved locally.
  final Map<String, String> localResolved;

  final int duplicateSavedCount;
  final int noiseSavedCount;

  int get totalSavedLocally => duplicateSavedCount + noiseSavedCount;
}

/// Outcome of a chapter translation run.
typedef ChapterTranslationResult = ({
  Map<String, String> translations,
  List<String> failedIds,
  int savedLocallyCount,
  bool cancelled,
});

/// Whole-chapter English → Persian translation service using the Gemini API.
///
/// PRIVACY GUARANTEE:
/// Only extracted English text strings (`i` = id, `t` = type, `x` = text)
/// are transmitted over HTTPS with the user's personal API key in the
/// `x-goog-api-key` header. **Zero comic images or page bytes ever leave the device.**
class GeminiTranslationService {
  GeminiTranslationService({
    http.Client? client,
    Future<void> Function(Duration)? sleepFn,
    Random? random,
  })  : _client = client ?? http.Client(),
        _sleep = sleepFn ?? Future<void>.delayed,
        _random = random ?? Random();

  final http.Client _client;
  final Future<void> Function(Duration) _sleep;
  final Random _random;

  static final RegExp _latinLetterPattern = RegExp(r'[A-Za-z]');
  static final RegExp _whitespacePattern = RegExp(r'\s+');
  static final RegExp _retryDelayPattern = RegExp(r'(\d+(?:\.\d+)?)s');

  static const String systemInstruction = '''
You are a veteran Iranian comic, manga & manhwa localization editor (مترجم و دیالوگ‌نویس حرفه‌ای کمیک، مانگا و مانهوا به فارسی طبیعی و دقیق).
Translate the JSON array of bubbles into **accurate, faithful, AND natural** Iranian Persian.

Input keys (compact format to save tokens, already in reading order):
- `i`: exact bubble id (copy EXACTLY as key in output JSON)
- `t`: `s` = speech_bubble, `n` = narration_box, `th` = thought_bubble
- `x`: English OCR text

Strict Accuracy Rules:
1. Faithful meaning first — NEVER omit ideas, invert negations ("not/never/can't"), change numbers/ranks/names, or invent lines.
2. Silently fix minor OCR typos (`l`/`I`, `0`/`O`, `rn`/`m`, stray punctuation) using chapter context.
3. Keep names, pronouns (تو vs شما), titles, and manhwa/game terms (Hunter, Guild, Gate, Dungeon, Level, Skill, Stat, Mana, System, Master, Sect) consistent.
4. Translate idioms and slang by TRUE contextual meaning (e.g., "pull it off" = از پسش بر اومدن, "look out" = مراقب باش, "dead meat" = کارت تمومه, "no way" = محاله).

Natural Non-Robotic Persian Voice:
5. For `s` and `th`: genuine spoken Iranian Persian (محاوره‌ای روان: «می‌خوام»، «نمی‌دونم»، «داره»، «یه»، «ولش کن»، «دمت گرم»). NEVER stiff/robotic phrasing («آیا حالت خوب است؟»، «من نمی‌توانم این را باور کنم»، redundant «من/تو/او»).
6. For `n`: crisp, cinematic, atmospheric Persian narration.
7. Concise, bubble-friendly lines with proper Persian `ی`/`ک` and ZWNJ نیم‌فاصله (`می‌رم`, `نمی‌شه`, `کتاب‌ها`).
8. Output ONLY a valid JSON object `{"id":"fa"}`. No markdown, no explanations, no extra keys.

Examples:
- "Are you out of your mind?!" -> "مگه عقلت رو از دست دادی؟!"
- "I didn't tell him anything." -> "هیچی بهش نگفتم."
- "Hold on, let me handle this." -> "وایسا، این یکی با خودم."
- "He cleared an S-rank dungeon alone." (n) -> "یک دانجن رنک S را تنهایی پاک‌سازی کرد."
''';

  /// Filters out non-translatable OCR noise (no Latin letters) and deduplicates
  /// identical lines so repeated SFX/exclamations only spend API quota once.
  static TranslationPlan prepareTranslationPlan(List<ComicBubble> bubbles) {
    final sorted = bubbles
        .where((b) => b.originalText.trim().isNotEmpty)
        .toList()
      ..sort((a, b) {
        final pageCmp = a.pageIndex.compareTo(b.pageIndex);
        if (pageCmp != 0) return pageCmp;
        return a.readingOrder.compareTo(b.readingOrder);
      });

    final toTranslate = <ComicBubble>[];
    final duplicateGroups = <String, List<String>>{};
    final localResolved = <String, String>{};
    final keyToRepId = <String, String>{};
    var duplicateSavedCount = 0;
    var noiseSavedCount = 0;

    for (final bubble in sorted) {
      final raw = bubble.originalText.trim();
      if (!_latinLetterPattern.hasMatch(raw)) {
        // Pure punctuation / numbers / ellipsis ("...", "?!", "12") — no API call needed.
        localResolved[bubble.id] = raw;
        noiseSavedCount++;
        continue;
      }

      final dedupKey =
          raw.replaceAll(_whitespacePattern, ' ').toLowerCase();
      final existingRepId = keyToRepId[dedupKey];
      if (existingRepId != null) {
        duplicateGroups[existingRepId]!.add(bubble.id);
        duplicateSavedCount++;
      } else {
        keyToRepId[dedupKey] = bubble.id;
        duplicateGroups[bubble.id] = [bubble.id];
        toTranslate.add(bubble);
      }
    }

    return TranslationPlan(
      toTranslate: toTranslate,
      duplicateGroups: duplicateGroups,
      localResolved: localResolved,
      duplicateSavedCount: duplicateSavedCount,
      noiseSavedCount: noiseSavedCount,
    );
  }

  /// Translates all bubbles with non-empty English text using token-lean
  /// batches, deduplication, incremental persistence, and smart 429 backoff.
  Future<ChapterTranslationResult> translateChapter({
    required String apiKey,
    required List<ComicBubble> bubbles,
    String model = AppConstants.defaultGeminiModel,
    int maxBubblesPerBatch = AppConstants.geminiMaxBubblesPerBatch,
    int maxCharsPerBatch = AppConstants.geminiMaxCharsPerBatch,
    Duration batchDelay = AppConstants.geminiBatchDelay,
    int maxRateLimitRetries = AppConstants.geminiMaxRateLimitRetries,
    List<List<String>> initialContext = const [],
    void Function(int completedBatches, int totalBatches)? onProgress,
    FutureOr<void> Function(
      Map<String, String> batchTranslations,
      List<String> batchFailedIds,
    )? onBatchTranslated,
    void Function(int waitSeconds, int attempt, int maxAttempts)?
        onRateLimitWait,
    bool Function()? isCancelled,
  }) async {
    final trimmedKey = apiKey.trim();
    if (trimmedKey.isEmpty) {
      throw const TranslationException(
        'کلید API جمینی تنظیم نشده است. لطفاً ابتدا کلید خود را در تنظیمات وارد کنید.',
      );
    }

    final plan = prepareTranslationPlan(bubbles);
    final allTranslations = <String, String>{};
    final failedIds = <String>[];

    // Resolve punctuation/noise bubbles locally with zero API quota usage.
    if (plan.localResolved.isNotEmpty) {
      allTranslations.addAll(plan.localResolved);
      await onBatchTranslated?.call(
        Map<String, String>.unmodifiable(plan.localResolved),
        const [],
      );
    }

    if (plan.toTranslate.isEmpty) {
      return (
        translations: allTranslations,
        failedIds: const <String>[],
        savedLocallyCount: plan.totalSavedLocally,
        cancelled: false,
      );
    }

    final batches = buildBatches(
      plan.toTranslate,
      maxChars: maxCharsPerBatch,
      maxItems: maxBubblesPerBatch,
    );
    final contextTail = <List<String>>[
      ...initialContext.take(AppConstants.geminiContextTailSize),
    ];
    var effectiveDelay = batchDelay;
    var cancelled = false;

    for (var i = 0; i < batches.length; i++) {
      if (isCancelled?.call() ?? false) {
        cancelled = true;
        break;
      }

      final batch = batches[i];
      final expectedIds = batch.map((b) => b.id).toSet();
      final batchTranslations = <String, String>{};
      final batchFailed = <String>[];
      var hitRateLimit = false;

      try {
        final result = await _sendBatchWithRetry(
          apiKey: trimmedKey,
          model: model,
          batch: batch,
          previousContext: List.unmodifiable(contextTail),
          maxRetries: maxRateLimitRetries,
          onRateLimitWait: onRateLimitWait,
          isCancelled: isCancelled,
        );

        if (result == null) {
          cancelled = true;
          break;
        }
        hitRateLimit = result.hadRateLimit;

        final parsed = parseStrictOrTolerantJson(
          rawResponse: result.rawText,
          expectedIds: expectedIds,
        );

        // Fan out each translated representative line to all duplicate bubble IDs.
        for (final entry in parsed.translations.entries) {
          final groupIds = plan.duplicateGroups[entry.key] ?? [entry.key];
          for (final id in groupIds) {
            batchTranslations[id] = entry.value;
          }
        }
        for (final missingId in parsed.missingIds) {
          final groupIds = plan.duplicateGroups[missingId] ?? [missingId];
          batchFailed.addAll(groupIds);
        }

        allTranslations.addAll(batchTranslations);
        failedIds.addAll(batchFailed);

        // Persist immediately so a later 429 or disconnect never loses this batch.
        if (batchTranslations.isNotEmpty || batchFailed.isNotEmpty) {
          await onBatchTranslated?.call(
            Map<String, String>.unmodifiable(batchTranslations),
            List<String>.unmodifiable(batchFailed),
          );
        }

        // Keep compact [en, fa] tail for tone/pronoun continuity.
        for (final bubble in batch) {
          final fa = parsed.translations[bubble.id];
          if (fa != null && fa.trim().isNotEmpty) {
            contextTail.add([
              bubble.originalText.trim(),
              fa.trim(),
            ]);
            if (contextTail.length > AppConstants.geminiContextTailSize) {
              contextTail.removeAt(0);
            }
          }
        }
      } on TranslationException {
        for (final id in expectedIds) {
          final groupIds = plan.duplicateGroups[id] ?? [id];
          batchFailed.addAll(groupIds);
        }
        failedIds.addAll(batchFailed);
        if (batchFailed.isNotEmpty) {
          await onBatchTranslated?.call(
            const {},
            List<String>.unmodifiable(batchFailed),
          );
        }
        rethrow;
      } catch (_) {
        for (final id in expectedIds) {
          final groupIds = plan.duplicateGroups[id] ?? [id];
          batchFailed.addAll(groupIds);
        }
        failedIds.addAll(batchFailed);
        if (batchFailed.isNotEmpty) {
          await onBatchTranslated?.call(
            const {},
            List<String>.unmodifiable(batchFailed),
          );
        }
      } finally {
        onProgress?.call(i + 1, batches.length);
      }

      // Adaptive slowdown: if Gemini asked us to slow down once, give remaining
      // batches extra breathing room so we stop tripping the RPM limit.
      if (hitRateLimit && effectiveDelay < const Duration(seconds: 12)) {
        final nextMs = min(12000, effectiveDelay.inMilliseconds + 2000);
        effectiveDelay = Duration(milliseconds: nextMs);
      }

      if (i < batches.length - 1 && !cancelled) {
        final keptGoing = await _waitInterruptible(
          effectiveDelay,
          isCancelled: isCancelled,
        );
        if (!keptGoing) {
          cancelled = true;
          break;
        }
      }
    }

    return (
      translations: allTranslations,
      failedIds: failedIds,
      savedLocallyCount: plan.totalSavedLocally,
      cancelled: cancelled,
    );
  }

  /// Splits bubbles into quota-friendly batches so fewer HTTP requests hit RPM
  /// limits while keeping context tight enough for accurate Flash-Lite output.
  static List<List<ComicBubble>> buildBatches(
    List<ComicBubble> bubbles, {
    int maxChars = AppConstants.geminiMaxCharsPerBatch,
    int maxItems = AppConstants.geminiMaxBubblesPerBatch,
  }) {
    final batches = <List<ComicBubble>>[];
    var current = <ComicBubble>[];
    var currentChars = 0;

    for (final bubble in bubbles) {
      // Compact format overhead per entry is ~26 chars (`{"i":"p0_b0","t":"s","x":""}`).
      final estimated = bubble.originalText.length + 28;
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

  /// Builds the strict text-only compact JSON payload sent to Gemini.
  static Map<String, dynamic> buildRequestBody(
    List<ComicBubble> batch, {
    List<List<String>> previousContext = const [],
  }) {
    final entries = batch
        .map(
          (b) => {
            'i': b.id,
            't': _compactType(b.type),
            'x': b.originalText.trim(),
          },
        )
        .toList();

    final promptBuffer = StringBuffer();
    if (previousContext.isNotEmpty) {
      promptBuffer.write('Context(do not output):');
      promptBuffer.writeln(jsonEncode(previousContext));
    }
    promptBuffer.write('Translate(${entries.length}):');
    promptBuffer.write(jsonEncode(entries));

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
            {'text': promptBuffer.toString()},
          ],
        },
      ],
      'generationConfig': {
        'responseMimeType': 'application/json',
      },
    };
  }

  static String _compactType(BubbleType type) {
    return switch (type) {
      BubbleType.speechBubble => 's',
      BubbleType.narrationBox => 'n',
      BubbleType.thoughtBubble => 'th',
    };
  }

  /// Extracts suggested retry wait time (in seconds) from HTTP `Retry-After`
  /// header or Gemini's JSON `error.details[*].retryDelay` field.
  static int? parseRetryDelaySeconds({
    Map<String, String> headers = const {},
    String body = '',
  }) {
    // 1. Check standard Retry-After header (case-insensitive).
    for (final entry in headers.entries) {
      if (entry.key.toLowerCase() == 'retry-after') {
        final parsed = double.tryParse(entry.value.trim());
        if (parsed != null && parsed > 0) {
          return parsed.ceil();
        }
      }
    }

    // 2. Check Gemini JSON error payload (`retryDelay: "34s"` or `"12.5s"`).
    if (body.isNotEmpty) {
      try {
        final decoded = jsonDecode(body);
        if (decoded is Map<String, dynamic>) {
          final error = decoded['error'];
          if (error is Map<String, dynamic>) {
            final details = error['details'];
            if (details is List) {
              for (final detail in details) {
                if (detail is Map && detail['retryDelay'] is String) {
                  final match = _retryDelayPattern
                      .firstMatch(detail['retryDelay'] as String);
                  final sec = double.tryParse(match?.group(1) ?? '');
                  if (sec != null && sec > 0) return sec.ceil();
                }
              }
            }
          }
        }
      } on FormatException {
        // Ignore non-JSON error bodies and fall back to regex below.
      }

      final fallbackMatch =
          RegExp(r'retry\s+in\s+(\d+(?:\.\d+)?)s', caseSensitive: false)
              .firstMatch(body);
      final sec = double.tryParse(fallbackMatch?.group(1) ?? '');
      if (sec != null && sec > 0) return sec.ceil();
    }

    return null;
  }

  /// Detects daily quota exhaustion (RPD) where short retries cannot succeed.
  static bool isDailyQuotaExhausted(String body) {
    if (body.isEmpty) return false;
    final lower = body.toLowerCase();
    return lower.contains('perday') ||
        lower.contains('per day') ||
        lower.contains('requestsperday') ||
        lower.contains('daily quota');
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

  Future<({String rawText, bool hadRateLimit})?> _sendBatchWithRetry({
    required String apiKey,
    required String model,
    required List<ComicBubble> batch,
    required List<List<String>> previousContext,
    required int maxRetries,
    void Function(int waitSeconds, int attempt, int maxAttempts)?
        onRateLimitWait,
    bool Function()? isCancelled,
  }) async {
    var hadRateLimit = false;

    for (var attempt = 0; attempt <= maxRetries; attempt++) {
      if (isCancelled?.call() ?? false) return null;

      final response = await _postBatch(
        apiKey: apiKey,
        model: model,
        batch: batch,
        previousContext: previousContext,
      );

      if (response.statusCode == 401 || response.statusCode == 403) {
        throw TranslationException(
          'کلید API جمینی نامعتبر است یا دسترسی لازم را ندارد.',
          statusCode: response.statusCode,
        );
      }

      if (response.statusCode == 429 || response.statusCode == 503) {
        hadRateLimit = true;
        final bodyText = utf8.decode(response.bodyBytes, allowMalformed: true);
        if (response.statusCode == 429 && isDailyQuotaExhausted(bodyText)) {
          throw const TranslationException(
            'سهمیه روزانه کلید Gemini تمام شده است. ترجمه دسته‌های قبلی ذخیره شد؛ فردا یا با کلید دارای سهمیه ادامه دهید.',
            statusCode: 429,
            isDailyQuota: true,
          );
        }

        if (attempt >= maxRetries) {
          throw TranslationException(
            response.statusCode == 429
                ? 'محدودیت تعداد درخواست Gemini (Rate Limit). ترجمه دسته‌های قبلی ذخیره شد؛ چند دقیقه دیگر دکمه ترجمه را بزنید تا از ادامه پیش برود.'
                : 'سرویس Gemini موقتاً شلوغ است. ترجمه دسته‌های قبلی ذخیره شد؛ کمی بعد دوباره تلاش کنید.',
            statusCode: response.statusCode,
          );
        }

        final hintedSec = parseRetryDelaySeconds(
          headers: response.headers,
          body: bodyText,
        );
        final expBackoffSec = 10 * (1 << attempt); // 10s, 20s, 40s
        final jitterSec = 1 + _random.nextInt(3); // +1..3s safety cushion
        final rawWaitSec = (hintedSec ?? expBackoffSec) + jitterSec;
        final waitSec = min(
          AppConstants.geminiMaxBackoffDelay.inSeconds,
          max(3, rawWaitSec),
        );

        final keptGoing = await _waitWithCountdown(
          waitSec,
          attempt: attempt + 1,
          maxAttempts: maxRetries,
          onTick: onRateLimitWait,
          isCancelled: isCancelled,
        );
        if (!keptGoing) return null;
        continue;
      }

      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw TranslationException(
          'خطا در دریافت پاسخ از Gemini API.',
          statusCode: response.statusCode,
        );
      }

      return (
        rawText: _extractResponseText(response.bodyBytes),
        hadRateLimit: hadRateLimit,
      );
    }

    throw const TranslationException(
      'محدودیت تعداد درخواست Gemini (Rate Limit). ترجمه دسته‌های قبلی ذخیره شد.',
      statusCode: 429,
    );
  }

  Future<http.Response> _postBatch({
    required String apiKey,
    required String model,
    required List<ComicBubble> batch,
    required List<List<String>> previousContext,
  }) {
    final safeModel = model.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '');
    final uri = Uri.https(
      AppConstants.geminiApiHost,
      '/v1beta/models/$safeModel:generateContent',
    );

    return _client
        .post(
          uri,
          headers: {
            'Content-Type': 'application/json; charset=utf-8',
            'x-goog-api-key': apiKey,
          },
          body: jsonEncode(
            buildRequestBody(batch, previousContext: previousContext),
          ),
        )
        .timeout(AppConstants.geminiTimeout);
  }

  String _extractResponseText(List<int> bodyBytes) {
    final jsonMap = jsonDecode(utf8.decode(bodyBytes));
    if (jsonMap is! Map<String, dynamic>) {
      throw const TranslationException('ساختار پاسخ Gemini نامعتبر است.');
    }

    final candidates = jsonMap['candidates'] as List<dynamic>? ?? const [];
    if (candidates.isEmpty) {
      throw const TranslationException('پاسخی از Gemini برگردانده نشد.');
    }

    final content = (candidates.first as Map<String, dynamic>)['content']
        as Map<String, dynamic>?;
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

  Future<bool> _waitWithCountdown(
    int totalSeconds, {
    required int attempt,
    required int maxAttempts,
    void Function(int waitSeconds, int attempt, int maxAttempts)? onTick,
    bool Function()? isCancelled,
  }) async {
    for (var remaining = totalSeconds; remaining > 0; remaining--) {
      if (isCancelled?.call() ?? false) return false;
      onTick?.call(remaining, attempt, maxAttempts);
      await _sleep(const Duration(seconds: 1));
    }
    return !(isCancelled?.call() ?? false);
  }

  Future<bool> _waitInterruptible(
    Duration duration, {
    bool Function()? isCancelled,
  }) async {
    if (duration <= Duration.zero) return !(isCancelled?.call() ?? false);
    const step = Duration(milliseconds: 250);
    var remaining = duration;
    while (remaining > Duration.zero) {
      if (isCancelled?.call() ?? false) return false;
      final slice = remaining > step ? step : remaining;
      await _sleep(slice);
      remaining -= slice;
    }
    return !(isCancelled?.call() ?? false);
  }

  void dispose() {
    _client.close();
  }
}
