import 'package:material_ui/material_ui.dart';

import '../../models/comic_models.dart';
import '../../services/persian_typesetter.dart';

/// Renders normalized-coordinate bubble masks, feathered interior cleaning,
/// manual eraser strokes, and auto-typeset Persian dialogue cleanly at any zoom
/// level or DPI.
class BubbleOverlay extends StatelessWidget {
  const BubbleOverlay({
    super.key,
    required this.pageData,
    required this.showTranslation,
    required this.eraserMode,
    required this.highlightOutlines,
    required this.onBubbleTap,
    required this.onEraserStroke,
    this.activeEraserColor = const Color(0xFFFFFFFF),
    this.activeEraserRadius = 0.025,
  });

  final ComicPageData? pageData;
  final bool showTranslation;
  final bool eraserMode;
  final bool highlightOutlines;
  final ValueChanged<ComicBubble> onBubbleTap;
  final ValueChanged<EraserStroke> onEraserStroke;
  final Color activeEraserColor;
  final double activeEraserRadius;

  @override
  Widget build(BuildContext context) {
    final data = pageData;
    if (data == null || !showTranslation) {
      return const SizedBox.shrink();
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final size = Size(constraints.maxWidth, constraints.maxHeight);
        if (size.width <= 1 || size.height <= 1) {
          return const SizedBox.shrink();
        }

        final content = Stack(
          fit: StackFit.expand,
          children: [
            // Layer 1: Manual touch eraser strokes (for complex textured bubbles).
            CustomPaint(
              painter: _EraserStrokesPainter(strokes: data.eraserStrokes),
              size: size,
            ),

            // Layer 2: Auto-cleaned bubbles + Persian auto-typeset text.
            for (final bubble in data.bubbles)
              _PositionedBubble(
                bubble: bubble,
                canvasSize: size,
                highlightOutline: highlightOutlines,
                onTap: eraserMode ? null : () => onBubbleTap(bubble),
              ),
          ],
        );

        if (!eraserMode) return content;

        return _EraserGestureSurface(
          canvasSize: size,
          color: activeEraserColor,
          radiusNormalized: activeEraserRadius,
          onStrokeComplete: onEraserStroke,
          child: content,
        );
      },
    );
  }
}

class _PositionedBubble extends StatelessWidget {
  const _PositionedBubble({
    required this.bubble,
    required this.canvasSize,
    required this.highlightOutline,
    required this.onTap,
  });

  final ComicBubble bubble;
  final Size canvasSize;
  final bool highlightOutline;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final rect = Rect.fromLTWH(
      bubble.rect.left * canvasSize.width,
      bubble.rect.top * canvasSize.height,
      bubble.rect.width * canvasSize.width,
      bubble.rect.height * canvasSize.height,
    );

    final displayText = bubble.translatedText.trim();
    final hasTranslation = displayText.isNotEmpty;
    final fillColor = Color(bubble.backgroundColorArgb);
    final textColor = Color(bubble.textColorArgb);
    final shape = bubble.effectiveShape;

    final layout = PersianTypesetter.fitTextInBubble(
      bubbleRect: Rect.fromLTWH(0, 0, rect.width, rect.height),
      text: displayText,
      isEllipse: shape == BubbleShape.ellipse,
      shape: shape,
      innerPaddingRatio: bubble.innerPaddingRatio,
      fontFamily: bubble.fontFamily,
      fontWeight: bubble.isShout ? FontWeight.w700 : FontWeight.w500,
      textColor: textColor,
      fontSizeOverride: bubble.fontSizeOverride,
    );

    return Positioned(
      left: rect.left,
      top: rect.top,
      width: rect.width,
      height: rect.height,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Stack(
          alignment: Alignment.center,
          children: [
            // Soft-feathered interior cleaning fill matching real bubble shape.
            if (hasTranslation || highlightOutline)
              CustomPaint(
                size: Size(rect.width, rect.height),
                painter: _FeatheredBubbleFillPainter(
                  color: hasTranslation
                      ? fillColor
                      : fillColor.withValues(alpha: 0.35),
                  shape: shape,
                  featherRatio: bubble.featherRatio,
                  highlightOutline: highlightOutline || bubble.translationFailed,
                  outlineColor: bubble.translationFailed
                      ? const Color(0xFFD66A6A)
                      : const Color(0xFFE0A44D),
                ),
              ),

            // Auto-typeset Persian RTL text with zero-clip safety net:
            // TextScaler.noScaling matches TextPainter exactly, and
            // FittedBox(scaleDown) guarantees no line is ever half-cut.
            if (hasTranslation)
              Positioned.fromRect(
                rect: layout.usableRect,
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.center,
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      maxWidth: layout.usableRect.width,
                    ),
                    child: Directionality(
                      textDirection: TextDirection.rtl,
                      child: Text(
                        PersianTypesetter.normalizePersianTypography(displayText),
                        textAlign: TextAlign.center,
                        textScaler: TextScaler.noScaling,
                        softWrap: true,
                        overflow: TextOverflow.visible,
                        style: layout.textStyle,
                      ),
                    ),
                  ),
                ),
              )
            else if (highlightOutline)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.65),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  bubble.translationFailed
                      ? 'خطا · لمس'
                      : '#${bubble.readingOrder + 1}',
                  style: const TextStyle(
                    fontSize: 10,
                    color: Colors.white,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _FeatheredBubbleFillPainter extends CustomPainter {
  const _FeatheredBubbleFillPainter({
    required this.color,
    required this.shape,
    required this.featherRatio,
    required this.highlightOutline,
    required this.outlineColor,
  });

  final Color color;
  final BubbleShape shape;
  final double featherRatio;
  final bool highlightOutline;
  final Color outlineColor;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final featherSigma =
        (size.shortestSide * featherRatio * 0.25).clamp(0.0, 6.0);

    final fillPaint = Paint()
      ..color = color
      ..style = PaintingStyle.fill;
    if (featherSigma > 0.3) {
      fillPaint.maskFilter = MaskFilter.blur(BlurStyle.normal, featherSigma);
    }

    // Slightly inset fill so crisp outer ink borders remain visible.
    final inset = (size.shortestSide * 0.035).clamp(1.0, 5.0);
    final innerRect = rect.deflate(inset);

    switch (shape) {
      case BubbleShape.ellipse:
        canvas.drawOval(innerRect, fillPaint);
      case BubbleShape.roundedRect:
      case BubbleShape.auto:
        final radius = Radius.circular(
          (innerRect.shortestSide * 0.28).clamp(4.0, 28.0),
        );
        canvas.drawRRect(RRect.fromRectAndRadius(innerRect, radius), fillPaint);
      case BubbleShape.rect:
        final radius = Radius.circular(
          (innerRect.shortestSide * 0.06).clamp(1.5, 6.0),
        );
        canvas.drawRRect(RRect.fromRectAndRadius(innerRect, radius), fillPaint);
    }

    if (highlightOutline) {
      final strokePaint = Paint()
        ..color = outlineColor.withValues(alpha: 0.85)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5;
      final outlineRect = rect.deflate(0.75);
      switch (shape) {
        case BubbleShape.ellipse:
          canvas.drawOval(outlineRect, strokePaint);
        case BubbleShape.roundedRect:
        case BubbleShape.auto:
          final r = Radius.circular(
            (outlineRect.shortestSide * 0.28).clamp(4.0, 28.0),
          );
          canvas.drawRRect(
            RRect.fromRectAndRadius(outlineRect, r),
            strokePaint,
          );
        case BubbleShape.rect:
          canvas.drawRect(outlineRect, strokePaint);
      }
    }
  }

  @override
  bool shouldRepaint(covariant _FeatheredBubbleFillPainter oldDelegate) {
    return oldDelegate.color != color ||
        oldDelegate.shape != shape ||
        oldDelegate.featherRatio != featherRatio ||
        oldDelegate.highlightOutline != highlightOutline ||
        oldDelegate.outlineColor != outlineColor;
  }
}

class _EraserStrokesPainter extends CustomPainter {
  const _EraserStrokesPainter({required this.strokes});

  final List<EraserStroke> strokes;

  @override
  void paint(Canvas canvas, Size size) {
    for (final stroke in strokes) {
      if (stroke.points.isEmpty) continue;
      final paint = Paint()
        ..color = Color(stroke.colorArgb)
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..style = PaintingStyle.stroke
        ..strokeWidth = stroke.radiusNormalized * size.shortestSide * 2;

      if (stroke.points.length == 1) {
        final pt = Offset(
          stroke.points.first.x * size.width,
          stroke.points.first.y * size.height,
        );
        canvas.drawCircle(pt, paint.strokeWidth * 0.5, paint..style = PaintingStyle.fill);
        continue;
      }

      final path = Path()
        ..moveTo(
          stroke.points.first.x * size.width,
          stroke.points.first.y * size.height,
        );
      for (var i = 1; i < stroke.points.length; i++) {
        path.lineTo(
          stroke.points[i].x * size.width,
          stroke.points[i].y * size.height,
        );
      }
      canvas.drawPath(path, paint);
    }
  }

  @override
  bool shouldRepaint(covariant _EraserStrokesPainter oldDelegate) {
    return oldDelegate.strokes != strokes;
  }
}

class _EraserGestureSurface extends StatefulWidget {
  const _EraserGestureSurface({
    required this.canvasSize,
    required this.color,
    required this.radiusNormalized,
    required this.onStrokeComplete,
    required this.child,
  });

  final Size canvasSize;
  final Color color;
  final double radiusNormalized;
  final ValueChanged<EraserStroke> onStrokeComplete;
  final Widget child;

  @override
  State<_EraserGestureSurface> createState() => _EraserGestureSurfaceState();
}

class _EraserGestureSurfaceState extends State<_EraserGestureSurface> {
  final List<NormalizedPoint> _activePoints = [];

  NormalizedPoint _toNorm(Offset local) {
    return NormalizedPoint(
      (local.dx / widget.canvasSize.width).clamp(0.0, 1.0),
      (local.dy / widget.canvasSize.height).clamp(0.0, 1.0),
    );
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onPanStart: (details) {
        setState(() {
          _activePoints
            ..clear()
            ..add(_toNorm(details.localPosition));
        });
      },
      onPanUpdate: (details) {
        setState(() {
          _activePoints.add(_toNorm(details.localPosition));
        });
      },
      onPanEnd: (_) {
        if (_activePoints.isNotEmpty) {
          widget.onStrokeComplete(
            EraserStroke(
              points: List.unmodifiable(_activePoints),
              radiusNormalized: widget.radiusNormalized,
              colorArgb: widget.color.toARGB32(),
            ),
          );
          setState(_activePoints.clear);
        }
      },
      child: Stack(
        fit: StackFit.expand,
        children: [
          widget.child,
          if (_activePoints.isNotEmpty)
            CustomPaint(
              painter: _EraserStrokesPainter(
                strokes: [
                  EraserStroke(
                    points: _activePoints,
                    radiusNormalized: widget.radiusNormalized,
                    colorArgb: widget.color.toARGB32(),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}
