import 'package:comicsub/models/comic_models.dart';
import 'package:comicsub/services/bubble_cleaner.dart';
import 'package:comicsub/services/persian_typesetter.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:material_ui/material_ui.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('PersianTypesetter.fitTextInBubble', () {
    test('fits short Persian text with large readable font and zero overflow', () {
      const rect = Rect.fromLTWH(0, 0, 220, 140);
      final result = PersianTypesetter.fitTextInBubble(
        bubbleRect: rect,
        text: 'سلام!',
        isEllipse: true,
      );

      expect(result.fitsCompletely, isTrue);
      expect(result.fontSize, greaterThan(14.0));
      expect(result.textSize.width, lessThanOrEqualTo(result.usableRect.width + 0.5));
      expect(result.textSize.height, lessThanOrEqualTo(result.usableRect.height + 0.5));
    });

    test('shrinks font size for long Persian dialogue without overflowing', () {
      const rect = Rect.fromLTWH(0, 0, 180, 120);
      const shortText = 'بیا!';
      const longText =
          'ما نباید اینجا بمانیم، چون اگر نیروهای دشمن قبل از طلوع آفتاب برسند هیچ راه فراری نخواهیم داشت و تمام نقشه نابود می‌شود.';

      final shortResult = PersianTypesetter.fitTextInBubble(
        bubbleRect: rect,
        text: shortText,
        isEllipse: true,
      );
      final longResult = PersianTypesetter.fitTextInBubble(
        bubbleRect: rect,
        text: longText,
        isEllipse: true,
      );

      expect(longResult.fitsCompletely, isTrue);
      expect(longResult.fontSize, lessThan(shortResult.fontSize));
      expect(longResult.textSize.width, lessThanOrEqualTo(longResult.usableRect.width + 0.5));
      expect(longResult.textSize.height, lessThanOrEqualTo(longResult.usableRect.height + 0.5));
    });

    test('fits text inside narrow vertical manga bubbles', () {
      const narrowVertical = Rect.fromLTWH(0, 0, 86, 230);
      final result = PersianTypesetter.fitTextInBubble(
        bubbleRect: narrowVertical,
        text: 'باورم نمی‌شه که واقعاً برگشتی!',
        isEllipse: true,
        innerPaddingRatio: 0.10,
      );

      expect(result.fitsCompletely, isTrue);
      expect(result.textSize.width, lessThanOrEqualTo(result.usableRect.width + 0.5));
      expect(result.textSize.height, lessThanOrEqualTo(result.usableRect.height + 0.5));
    });

    test('rectangle narration box offers more usable space than ellipse', () {
      const rect = Rect.fromLTWH(0, 0, 200, 120);
      const caption = 'سه سال پیش در یک شب بارانی، همه‌چیز تغییر کرد.';

      final ellipse = PersianTypesetter.fitTextInBubble(
        bubbleRect: rect,
        text: caption,
        shape: BubbleShape.ellipse,
      );
      final rounded = PersianTypesetter.fitTextInBubble(
        bubbleRect: rect,
        text: caption,
        shape: BubbleShape.roundedRect,
      );
      final box = PersianTypesetter.fitTextInBubble(
        bubbleRect: rect,
        text: caption,
        shape: BubbleShape.rect,
      );

      expect(rounded.fitsCompletely, isTrue);
      expect(box.fitsCompletely, isTrue);
      expect(rounded.usableRect.width, greaterThan(ellipse.usableRect.width));
      expect(box.fontSize, greaterThanOrEqualTo(ellipse.fontSize));
    });

    test('preserves ZWNJ (نیم‌فاصله) and normalizes Arabic yeh/kaf', () {
      const raw = 'كتاب\u200Cها را نمي\u200Cخواهم   بخوانم';
      final normalized = PersianTypesetter.normalizePersianTypography(raw);

      expect(normalized, equals('کتاب\u200Cها را نمی\u200Cخواهم بخوانم'));
      expect(normalized.contains('\u200C'), isTrue);
      expect(normalized.contains('\u064A'), isFalse);
      expect(normalized.contains('\u0643'), isFalse);
    });
  });

  group('BubbleShape classification & serialization', () {
    test('detects sharp rect vs oval bubbles from corner fill pixels', () {
      const roi = NormalizedRect(left: 0, top: 0, width: 1, height: 1);

      // Sharp white rectangle box
      final rectImg = img.Image(width: 100, height: 80);
      img.fill(rectImg, color: img.ColorRgb8(255, 255, 255));
      expect(
        BubbleCleaner.detectBubbleShape(rectImg, roi, 0xFFFFFFFF),
        equals(BubbleShape.rect),
      );

      // Classic white oval on dark comic background
      final ovalImg = img.Image(width: 100, height: 100);
      img.fill(ovalImg, color: img.ColorRgb8(20, 20, 20));
      img.fillCircle(ovalImg, x: 50, y: 50, radius: 46, color: img.ColorRgb8(255, 255, 255));
      expect(
        BubbleCleaner.detectBubbleShape(ovalImg, roi, 0xFFFFFFFF),
        equals(BubbleShape.ellipse),
      );
    });

    test('ComicBubble round-trips shape and defaults legacy JSON to roundedRect', () {
      const bubble = ComicBubble(
        id: 'p0_b0',
        pageIndex: 0,
        rect: NormalizedRect(left: 0.1, top: 0.1, width: 0.3, height: 0.2),
        type: BubbleType.speechBubble,
        confidence: 0.9,
        shape: BubbleShape.ellipse,
      );
      final parsed = ComicBubble.fromJson(bubble.toJson());
      expect(parsed.shape, equals(BubbleShape.ellipse));
      expect(parsed.effectiveShape, equals(BubbleShape.ellipse));

      final legacyJson = bubble.toJson()..remove('shape');
      final legacy = ComicBubble.fromJson(legacyJson);
      expect(legacy.shape, equals(BubbleShape.auto));
      expect(legacy.effectiveShape, equals(BubbleShape.roundedRect));
    });
  });
}
