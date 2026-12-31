import '../models/comic_models.dart';

/// Sorts detected comic speech bubbles into natural reading order:
/// - Manga (`ReadingMode.horizontalRtl`): top-to-bottom row grouping, right-to-left within rows.
/// - Western (`ReadingMode.horizontalLtr` / `verticalScroll`): top-to-bottom row grouping, left-to-right within rows.
class ReadingOrderSorter {
  ReadingOrderSorter._();

  /// Returns a new list with `readingOrder` reassigned sequentially (0..n-1).
  static List<ComicBubble> sortBubbles(
    List<ComicBubble> bubbles,
    ReadingMode mode, {
    double rowToleranceRatio = 0.55,
  }) {
    if (bubbles.length <= 1) {
      if (bubbles.isEmpty) return const [];
      return [bubbles.first.copyWith(readingOrder: 0)];
    }

    // First sort primarily by top Y coordinate so row clustering is stable.
    final byTop = List<ComicBubble>.from(bubbles)
      ..sort((a, b) {
        final cmp = a.rect.centerY.compareTo(b.rect.centerY);
        if (cmp != 0) return cmp;
        return mode.isRtl
            ? b.rect.centerX.compareTo(a.rect.centerX)
            : a.rect.centerX.compareTo(b.rect.centerX);
      });

    // Group bubbles that vertically overlap into horizontal reading bands (rows).
    final rows = <List<ComicBubble>>[];
    for (final bubble in byTop) {
      if (rows.isEmpty) {
        rows.add([bubble]);
        continue;
      }

      final currentRow = rows.last;
      final rowAnchor = currentRow.first;
      final rowAvgCenterY = currentRow.fold<double>(
            0.0,
            (sum, b) => sum + b.rect.centerY,
          ) /
          currentRow.length;
      final minHeight = bubble.rect.height < rowAnchor.rect.height
          ? bubble.rect.height
          : rowAnchor.rect.height;
      final tolerance = (minHeight * rowToleranceRatio).clamp(0.035, 0.16);

      final verticallyClose =
          (bubble.rect.centerY - rowAvgCenterY).abs() <= tolerance;

      // Also check explicit vertical overlap with any element in the current row.
      final overlapsRow = currentRow.any((existing) {
        final overlapTop =
            bubble.rect.top > existing.rect.top ? bubble.rect.top : existing.rect.top;
        final overlapBottom = bubble.rect.bottom < existing.rect.bottom
            ? bubble.rect.bottom
            : existing.rect.bottom;
        final overlap = overlapBottom - overlapTop;
        final shorter = bubble.rect.height < existing.rect.height
            ? bubble.rect.height
            : existing.rect.height;
        return shorter > 0 && (overlap / shorter) >= 0.45;
      });

      if (verticallyClose || overlapsRow) {
        currentRow.add(bubble);
      } else {
        rows.add([bubble]);
      }
    }

    // Sort rows top-to-bottom by average centerY.
    rows.sort((a, b) {
      final ay = a.fold<double>(0, (s, e) => s + e.rect.centerY) / a.length;
      final by = b.fold<double>(0, (s, e) => s + e.rect.centerY) / b.length;
      return ay.compareTo(by);
    });

    // Sort inside each row RTL (manga) or LTR (Western/webtoon).
    final sorted = <ComicBubble>[];
    var order = 0;
    for (final row in rows) {
      row.sort((a, b) {
        final cmp = mode.isRtl
            ? b.rect.centerX.compareTo(a.rect.centerX)
            : a.rect.centerX.compareTo(b.rect.centerX);
        if (cmp != 0) return cmp;
        return a.rect.top.compareTo(b.rect.top);
      });
      for (final b in row) {
        sorted.add(b.copyWith(readingOrder: order++));
      }
    }
    return sorted;
  }
}
