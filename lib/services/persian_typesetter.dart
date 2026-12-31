import 'package:material_ui/material_ui.dart';

import '../core/constants.dart';

/// Output of [PersianTypesetter.fitTextInBubble].
class BubbleLayoutResult {
  const BubbleLayoutResult({
    required this.fontSize,
    required this.usableRect,
    required this.textSize,
    required this.lineHeight,
    required this.fitsCompletely,
    required this.textStyle,
  });

  final double fontSize;
  final Rect usableRect;
  final Size textSize;
  final double lineHeight;
  final bool fitsCompletely;
  final TextStyle textStyle;
}

/// Offline Persian (RTL) auto-typesetter with binary-search font fitting for
/// both elliptical speech bubbles and rectangular narration/caption boxes.
class PersianTypesetter {
  PersianTypesetter._();

  /// Computes the maximum readable font size so [text] wraps and fits cleanly
  /// inside [bubbleRect] with zero overflow and safe margins.
  ///
  /// - Supports `isEllipse` (inscribed safe region for rounded speech/thought bubbles)
  ///   and rectangle mode (narration boxes / captions).
  /// - Uses binary search over `[minFontSize, maxFontSize]`.
  /// - Preserves Persian RTL directionality and ZWNJ (`\u200C` / نیم‌فاصله).
  static BubbleLayoutResult fitTextInBubble({
    required Rect bubbleRect,
    required String text,
    bool isEllipse = true,
    double innerPaddingRatio = 0.10,
    String fontFamily = AppConstants.fontDialogue,
    FontWeight fontWeight = FontWeight.w500,
    Color textColor = const Color(0xFF141414),
    double minFontSize = 6.0,
    double maxFontSize = 42.0,
    double lineHeight = 1.28,
    double? fontSizeOverride,
  }) {
    final safePadding = innerPaddingRatio.clamp(0.02, 0.30);
    final padX = bubbleRect.width * safePadding;
    final padY = bubbleRect.height * safePadding;

    final paddedRect = Rect.fromLTWH(
      bubbleRect.left + padX,
      bubbleRect.top + padY,
      (bubbleRect.width - 2 * padX).clamp(1.0, double.infinity),
      (bubbleRect.height - 2 * padY).clamp(1.0, double.infinity),
    );

    // For elliptical bubbles, inscribe a safe box inside the ellipse so corner
    // lines do not touch or clip curved bubble outlines.
    final usableWidth =
        isEllipse ? paddedRect.width * 0.78 : paddedRect.width;
    final usableHeight =
        isEllipse ? paddedRect.height * 0.76 : paddedRect.height;

    final usableRect = Rect.fromCenter(
      center: paddedRect.center,
      width: usableWidth.clamp(1.0, double.infinity),
      height: usableHeight.clamp(1.0, double.infinity),
    );

    final normalizedText = normalizePersianTypography(text);
    if (normalizedText.isEmpty) {
      final size = (fontSizeOverride ?? minFontSize).clamp(minFontSize, maxFontSize);
      return BubbleLayoutResult(
        fontSize: size,
        usableRect: usableRect,
        textSize: Size.zero,
        lineHeight: lineHeight,
        fitsCompletely: true,
        textStyle: TextStyle(
          fontFamily: fontFamily,
          fontSize: size,
          fontWeight: fontWeight,
          height: lineHeight,
          color: textColor,
        ),
      );
    }

    if (fontSizeOverride != null) {
      final forced = fontSizeOverride.clamp(minFontSize, 72.0);
      final metrics = _measureText(
        text: normalizedText,
        maxWidth: usableRect.width,
        fontSize: forced,
        fontFamily: fontFamily,
        fontWeight: fontWeight,
        height: lineHeight,
        color: textColor,
      );
      return BubbleLayoutResult(
        fontSize: forced,
        usableRect: usableRect,
        textSize: metrics.size,
        lineHeight: lineHeight,
        fitsCompletely: metrics.size.width <= usableRect.width + 0.5 &&
            metrics.size.height <= usableRect.height + 0.5,
        textStyle: metrics.style,
      );
    }

    final effectiveMax = maxFontSize.clamp(minFontSize, 64.0);
    var low = minFontSize;
    var high = effectiveMax;
    var bestFontSize = minFontSize;
    var bestSize = Size.zero;
    var bestFits = false;
    TextStyle bestStyle = TextStyle(
      fontFamily: fontFamily,
      fontSize: minFontSize,
      fontWeight: fontWeight,
      height: lineHeight,
      color: textColor,
    );

    // Binary search (~16 iterations gives <0.01px precision).
    for (var i = 0; i < 16; i++) {
      final mid = (low + high) * 0.5;
      final measured = _measureText(
        text: normalizedText,
        maxWidth: usableRect.width,
        fontSize: mid,
        fontFamily: fontFamily,
        fontWeight: fontWeight,
        height: lineHeight,
        color: textColor,
      );

      final fitsBox = measured.size.width <= usableRect.width + 0.25 &&
          measured.size.height <= usableRect.height + 0.25;

      // Extra ellipse boundary check on rendered line widths.
      final fitsShape = !isEllipse ||
          _linesFitInEllipse(
            lines: measured.lines,
            ellipseWidth: paddedRect.width,
            ellipseHeight: paddedRect.height,
            totalHeight: measured.size.height,
          );

      if (fitsBox && fitsShape) {
        bestFontSize = mid;
        bestSize = measured.size;
        bestStyle = measured.style;
        bestFits = true;
        low = mid;
      } else {
        high = mid;
      }
    }

    if (!bestFits) {
      final minMeasured = _measureText(
        text: normalizedText,
        maxWidth: usableRect.width,
        fontSize: minFontSize,
        fontFamily: fontFamily,
        fontWeight: fontWeight,
        height: lineHeight,
        color: textColor,
      );
      bestFontSize = minFontSize;
      bestSize = minMeasured.size;
      bestStyle = minMeasured.style;
      bestFits = minMeasured.size.width <= usableRect.width + 0.5 &&
          minMeasured.size.height <= usableRect.height + 0.5;
    }

    return BubbleLayoutResult(
      fontSize: bestFontSize,
      usableRect: usableRect,
      textSize: bestSize,
      lineHeight: lineHeight,
      fitsCompletely: bestFits,
      textStyle: bestStyle,
    );
  }

  /// Normalizes Arabic yeh/kaf to standard Persian glyphs and collapses stray
  /// spaces while strictly preserving ZWNJ (`\u200C`).
  static String normalizePersianTypography(String input) {
    return input
        .replaceAll('\u064A', '\u06CC') // Arabic Yeh -> Persian Yeh
        .replaceAll('\u0643', '\u06A9') // Arabic Kaf -> Persian Kaf
        .replaceAll('\r\n', '\n')
        .replaceAll(RegExp(r'[ \t]+'), ' ')
        .replaceAll(RegExp(r' *\n *'), '\n')
        .trim();
  }

  static _MeasuredText _measureText({
    required String text,
    required double maxWidth,
    required double fontSize,
    required String fontFamily,
    required FontWeight fontWeight,
    required double height,
    required Color color,
  }) {
    final style = TextStyle(
      fontFamily: fontFamily,
      fontSize: fontSize,
      fontWeight: fontWeight,
      height: height,
      color: color,
    );
    final painter = TextPainter(
      text: TextSpan(text: text, style: style),
      textDirection: TextDirection.rtl,
      textAlign: TextAlign.center,
    )..layout(minWidth: 0, maxWidth: maxWidth);

    final lines = painter.computeLineMetrics();
    final size = painter.size;
    painter.dispose();
    return _MeasuredText(size: size, lines: lines, style: style);
  }

  static bool _linesFitInEllipse({
    required List<LineMetrics> lines,
    required double ellipseWidth,
    required double ellipseHeight,
    required double totalHeight,
  }) {
    if (lines.isEmpty) return true;
    final rx = ellipseWidth * 0.5;
    final ry = ellipseHeight * 0.5;
    if (rx <= 0 || ry <= 0) return false;

    final startY = -totalHeight * 0.5;
    for (final line in lines) {
      // Check both top and bottom corners of each line inside the ellipse.
      final yTop = startY + (line.baseline - line.ascent);
      final yBottom = startY + (line.baseline + line.descent);
      final halfW = line.width * 0.5;
      for (final y in [yTop, yBottom]) {
        final normX = halfW / rx;
        final normY = y / ry;
        if ((normX * normX + normY * normY) > 1.02) {
          return false;
        }
      }
    }
    return true;
  }
}

class _MeasuredText {
  const _MeasuredText({
    required this.size,
    required this.lines,
    required this.style,
  });

  final Size size;
  final List<LineMetrics> lines;
  final TextStyle style;
}
