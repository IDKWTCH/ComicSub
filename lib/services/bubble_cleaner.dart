import 'package:image/image.dart' as img;

import '../models/comic_models.dart';

/// Result of analyzing a bubble ROI for non-destructive interior cleaning.
class BubbleCleaningStyle {
  const BubbleCleaningStyle({
    required this.fillColorArgb,
    required this.textColorArgb,
    required this.isDarkBubble,
    required this.featherRatio,
  });

  final int fillColorArgb;
  final int textColorArgb;
  final bool isDarkBubble;
  final double featherRatio;
}

/// Smart border-sampling bubble cleaner that preserves comic outlines by
/// estimating the dominant interior fill color (median/mode) strictly inside
/// the ROI margin and pairing it with high-contrast Persian text color.
class BubbleCleaner {
  BubbleCleaner._();

  /// Samples pixels along an inner ring of [rect] to avoid outer black ink
  /// outlines and interior text strokes. Returns a high-contrast text color.
  static BubbleCleaningStyle analyzeBubbleFill(
    img.Image pageImage,
    NormalizedRect rect, {
    double defaultFeatherRatio = 0.08,
  }) {
    final w = pageImage.width;
    final h = pageImage.height;
    if (w <= 2 || h <= 2) {
      return BubbleCleaningStyle(
        fillColorArgb: 0xFFFFFFFF,
        textColorArgb: 0xFF141414,
        isDarkBubble: false,
        featherRatio: defaultFeatherRatio,
      );
    }

    final x0 = (rect.left * w).round().clamp(0, w - 1);
    final y0 = (rect.top * h).round().clamp(0, h - 1);
    final x1 = (rect.right * w).round().clamp(x0 + 1, w);
    final y1 = (rect.bottom * h).round().clamp(y0 + 1, h);

    final bw = x1 - x0;
    final bh = y1 - y0;
    final insetX = (bw * 0.09).round().clamp(1, (bw ~/ 4).clamp(1, 20));
    final insetY = (bh * 0.09).round().clamp(1, (bh ~/ 4).clamp(1, 20));

    final samples = <int>[];
    final stepX = (bw / 24).ceil().clamp(1, 8);
    final stepY = (bh / 24).ceil().clamp(1, 8);

    void addSample(int x, int y) {
      final px = pageImage.getPixel(x.clamp(0, w - 1), y.clamp(0, h - 1));
      final r = px.r.toInt();
      final g = px.g.toInt();
      final b = px.b.toInt();
      samples.add((0xFF << 24) | (r << 16) | (g << 8) | b);
    }

    // Top & bottom inner ring strips
    for (var x = x0 + insetX; x < x1 - insetX; x += stepX) {
      addSample(x, y0 + insetY);
      addSample(x, y1 - insetY - 1);
    }
    // Left & right inner ring strips
    for (var y = y0 + insetY; y < y1 - insetY; y += stepY) {
      addSample(x0 + insetX, y);
      addSample(x1 - insetX - 1, y);
    }

    if (samples.isEmpty) {
      return BubbleCleaningStyle(
        fillColorArgb: 0xFFFFFFFF,
        textColorArgb: 0xFF141414,
        isDarkBubble: false,
        featherRatio: defaultFeatherRatio,
      );
    }

    final fillArgb = _dominantColorMedianMode(samples);
    final r = (fillArgb >> 16) & 0xFF;
    final g = (fillArgb >> 8) & 0xFF;
    final b = fillArgb & 0xFF;
    final luminance = (0.299 * r + 0.587 * g + 0.114 * b) / 255.0;
    final isDark = luminance < 0.45;

    return BubbleCleaningStyle(
      fillColorArgb: fillArgb,
      textColorArgb: isDark ? 0xFFF5F3EE : 0xFF141414,
      isDarkBubble: isDark,
      featherRatio: defaultFeatherRatio,
    );
  }

  /// Classifies a detected bubble's real interior shape by checking how closely
  /// its 4 corners match the dominant interior [fillColorArgb].
  ///
  /// Immune to interior text strokes because only outer corner quadrants are
  /// inspected:
  /// - Corners filled near `6%` inset → `BubbleShape.rect` (sharp box/caption)
  /// - Corners filled near `13%` inset → `BubbleShape.roundedRect` (manhwa rounded box/pill)
  /// - Otherwise → `BubbleShape.ellipse` (classic oval/circular comic bubble)
  static BubbleShape detectBubbleShape(
    img.Image pageImage,
    NormalizedRect rect,
    int fillColorArgb, {
    BubbleType type = BubbleType.speechBubble,
  }) {
    if (type == BubbleType.narrationBox) return BubbleShape.rect;

    final w = pageImage.width;
    final h = pageImage.height;
    if (w <= 4 || h <= 4) return BubbleShape.roundedRect;

    final x0 = (rect.left * w).round().clamp(0, w - 1);
    final y0 = (rect.top * h).round().clamp(0, h - 1);
    final x1 = (rect.right * w).round().clamp(x0 + 1, w);
    final y1 = (rect.bottom * h).round().clamp(y0 + 1, h);

    final bw = x1 - x0;
    final bh = y1 - y0;
    if (bw < 16 || bh < 16) return BubbleShape.roundedRect;

    final fr = (fillColorArgb >> 16) & 0xFF;
    final fg = (fillColorArgb >> 8) & 0xFF;
    final fb = fillColorArgb & 0xFF;

    bool matchesFill(int x, int y) {
      final px = pageImage.getPixel(x.clamp(0, w - 1), y.clamp(0, h - 1));
      final dr = px.r.toInt() - fr;
      final dg = px.g.toInt() - fg;
      final db = px.b.toInt() - fb;
      return (dr * dr + dg * dg + db * db) <= 38 * 38 * 3;
    }

    int cornerMatchCount(double ratio) {
      final ox = (bw * ratio).round().clamp(1, (bw ~/ 3).clamp(1, 36));
      final oy = (bh * ratio).round().clamp(1, (bh ~/ 3).clamp(1, 36));
      var matches = 0;
      if (matchesFill(x0 + ox, y0 + oy)) matches++;
      if (matchesFill(x1 - 1 - ox, y0 + oy)) matches++;
      if (matchesFill(x0 + ox, y1 - 1 - oy)) matches++;
      if (matchesFill(x1 - 1 - ox, y1 - 1 - oy)) matches++;
      return matches;
    }

    final outerMatches = cornerMatchCount(0.055);
    if (outerMatches >= 3) return BubbleShape.rect;

    final midMatches = cornerMatchCount(0.125);
    if (midMatches >= 3) return BubbleShape.roundedRect;

    // Very wide or very tall speech containers behave far better as roundedRect.
    final aspect = (bw / bh);
    if (aspect > 2.3 || aspect < 0.48) return BubbleShape.roundedRect;

    return BubbleShape.ellipse;
  }

  /// Buckets RGB values (quantized to multiples of 8) to find the dominant
  /// mode bucket, then returns the per-channel median inside that bucket.
  static int _dominantColorMedianMode(List<int> argbSamples) {
    final buckets = <int, List<int>>{};
    for (final c in argbSamples) {
      final rq = (((c >> 16) & 0xFF) >> 3);
      final gq = (((c >> 8) & 0xFF) >> 3);
      final bq = ((c & 0xFF) >> 3);
      final key = (rq << 10) | (gq << 5) | bq;
      buckets.putIfAbsent(key, () => []).add(c);
    }

    var bestBucket = buckets.values.first;
    for (final list in buckets.values) {
      if (list.length > bestBucket.length) {
        bestBucket = list;
      }
    }

    final rs = bestBucket.map((c) => (c >> 16) & 0xFF).toList()..sort();
    final gs = bestBucket.map((c) => (c >> 8) & 0xFF).toList()..sort();
    final bs = bestBucket.map((c) => c & 0xFF).toList()..sort();
    final mid = bestBucket.length ~/ 2;
    return (0xFF << 24) | (rs[mid] << 16) | (gs[mid] << 8) | bs[mid];
  }
}
