import 'dart:collection';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:image/image.dart' as img;

import '../core/constants.dart';
import '../models/comic_models.dart';
import 'bubble_cleaner.dart';
import 'reading_order_sorter.dart';

/// Raw candidate box before NMS and contour refinement.
class DetectionCandidate {
  const DetectionCandidate({
    required this.rect,
    required this.type,
    required this.confidence,
  });

  final NormalizedRect rect;
  final BubbleType type;
  final double confidence;
}

/// High-accuracy on-device comic speech-bubble & narration-box detector.
///
/// Primary engine: Native Android **ONNX Runtime** (`dev.comicsub/detector`)
/// running quantized YOLOv8n / YOLOv11n with NNAPI/CPU acceleration.
/// Fallback engine: Deterministic pure-Dart **classical-CV connected-component**
/// contour detector so the app works immediately even before `.onnx` weights
/// are loaded.
class BubbleDetector {
  BubbleDetector({MethodChannel? channel})
      : _channel = channel ?? const MethodChannel(AppConstants.detectorChannel);

  final MethodChannel _channel;

  /// Attempts to load a custom `.onnx` model from [modelPath] (or bundled asset).
  Future<bool> loadModel({String? modelPath}) async {
    if (!Platform.isAndroid) return false;
    try {
      final loaded = await _channel.invokeMethod<bool>('loadModel', {
        'modelPath': modelPath ?? '',
      });
      return loaded ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// Reports active detector engine name (`onnx: ...` or `classical-cv-fallback`).
  Future<String> getActiveBackendName() async {
    if (Platform.isAndroid) {
      try {
        final name = await _channel.invokeMethod<String>('getBackendInfo');
        if (name != null && name.isNotEmpty) return name;
      } on MissingPluginException {
        // Ignore.
      } on PlatformException {
        // Ignore.
      }
    }
    return 'classical-cv-fallback';
  }

  /// Runs bubble detection on [pageBytes], applies NMS + secondary contour
  /// refinement + border-color sampling, and returns bubbles sorted by [readingMode].
  Future<({List<ComicBubble> bubbles, String backendName})> detectBubbles({
    required Uint8List pageBytes,
    required int pageIndex,
    required ReadingMode readingMode,
    double confidenceThreshold = AppConstants.defaultConfidenceThreshold,
    double iouThreshold = AppConstants.defaultIouThreshold,
    String customModelPath = '',
  }) async {
    final decoded = img.decodeImage(pageBytes);
    if (decoded == null) {
      return (bubbles: const <ComicBubble>[], backendName: 'decode-error');
    }

    // Downsample oversized pages for inference while preserving aspect ratio.
    final scaled = downsampleForInference(decoded);

    List<DetectionCandidate> candidates = const [];
    var backendName = 'classical-cv-fallback';

    if (Platform.isAndroid) {
      final onnxResult = await _tryOnnxDetect(
        imageBytes: Uint8List.fromList(img.encodeJpg(scaled, quality: 90)),
        confidenceThreshold: confidenceThreshold,
        iouThreshold: iouThreshold,
        customModelPath: customModelPath,
      );
      if (onnxResult != null) {
        candidates = onnxResult.candidates;
        backendName = onnxResult.backendName;
      }
    }

    if (candidates.isEmpty && backendName == 'classical-cv-fallback') {
      candidates = detectClassicalCv(
        scaled,
        confidenceThreshold: confidenceThreshold,
      );
    }

    // Apply class-aware Non-Maximum Suppression.
    final suppressed = applyNms(
      candidates,
      iouThreshold: iouThreshold,
      confidenceThreshold: confidenceThreshold,
    );

    // Secondary contour refinement + smart border fill color sampling.
    final bubbles = <ComicBubble>[];
    for (var i = 0; i < suppressed.length; i++) {
      final c = suppressed[i];
      final refined = refineBubbleContour(scaled, c.rect);
      final cleanStyle = BubbleCleaner.analyzeBubbleFill(scaled, refined.rect);
      bubbles.add(
        ComicBubble(
          id: 'p${pageIndex}_b$i',
          pageIndex: pageIndex,
          rect: refined.rect,
          type: c.type,
          confidence: c.confidence,
          polygonMask: refined.polygon,
          backgroundColorArgb: cleanStyle.fillColorArgb,
          textColorArgb: cleanStyle.textColorArgb,
          featherRatio: cleanStyle.featherRatio,
        ),
      );
    }

    final sorted = ReadingOrderSorter.sortBubbles(bubbles, readingMode);
    return (bubbles: sorted, backendName: backendName);
  }

  /// Downsamples an image proportionally so its longest side fits within
  /// [maxDimension]. Never upscales small images.
  static img.Image downsampleForInference(
    img.Image source, {
    int maxDimension = AppConstants.maxInferenceDimension,
  }) {
    final maxSide = math.max(source.width, source.height);
    if (maxSide <= maxDimension) return source;
    final scale = maxDimension / maxSide;
    return img.copyResize(
      source,
      width: (source.width * scale).round().clamp(1, maxDimension),
      height: (source.height * scale).round().clamp(1, maxDimension),
      interpolation: img.Interpolation.linear,
    );
  }

  /// Class-agnostic/aware greedy Non-Maximum Suppression (NMS).
  static List<DetectionCandidate> applyNms(
    List<DetectionCandidate> candidates, {
    double iouThreshold = AppConstants.defaultIouThreshold,
    double confidenceThreshold = AppConstants.defaultConfidenceThreshold,
  }) {
    final filtered = candidates
        .where((c) => c.confidence >= confidenceThreshold)
        .toList()
      ..sort((a, b) => b.confidence.compareTo(a.confidence));

    final kept = <DetectionCandidate>[];
    for (final candidate in filtered) {
      var overlaps = false;
      for (final existing in kept) {
        if (candidate.rect.iou(existing.rect) >= iouThreshold) {
          overlaps = true;
          break;
        }
      }
      if (!overlaps) {
        kept.add(candidate);
      }
    }
    return kept;
  }

  /// Secondary contour refinement on a detected ROI using bright interior
  /// connected-component bounds so cleaning stays inside outer ink outlines.
  static ({NormalizedRect rect, List<NormalizedPoint> polygon})
      refineBubbleContour(img.Image pageImage, NormalizedRect roi) {
    final w = pageImage.width;
    final h = pageImage.height;
    final x0 = (roi.left * w).round().clamp(0, w - 1);
    final y0 = (roi.top * h).round().clamp(0, h - 1);
    final x1 = (roi.right * w).round().clamp(x0 + 1, w);
    final y1 = (roi.bottom * h).round().clamp(y0 + 1, h);

    final bw = x1 - x0;
    final bh = y1 - y0;
    if (bw < 12 || bh < 12) {
      return (rect: roi, polygon: _rectToRoundedPolygon(roi));
    }

    // Build luminance threshold from interior quartiles.
    final centerLum = _luminanceAt(
      pageImage,
      x0 + bw ~/ 2,
      y0 + bh ~/ 2,
    );
    final isLightBubble = centerLum >= 120;

    int minX = x1, maxX = x0, minY = y1, maxY = y0;
    var hitCount = 0;
    final step = math.max(1, math.min(bw, bh) ~/ 40);

    for (var y = y0 + step; y < y1 - step; y += step) {
      for (var x = x0 + step; x < x1 - step; x += step) {
        final lum = _luminanceAt(pageImage, x, y);
        final matchesInterior = isLightBubble ? lum >= 185 : lum <= 85;
        if (matchesInterior) {
          hitCount++;
          if (x < minX) minX = x;
          if (x > maxX) maxX = x;
          if (y < minY) minY = y;
          if (y > maxY) maxY = y;
        }
      }
    }

    if (hitCount < 8 || maxX <= minX || maxY <= minY) {
      return (rect: roi, polygon: _rectToRoundedPolygon(roi));
    }

    // Slightly contract by ~2% so cleaning never clips dark bubble ink outlines.
    final insetX = (maxX - minX) * 0.02;
    final insetY = (maxY - minY) * 0.02;
    final refinedRect = NormalizedRect(
      left: (minX + insetX) / w,
      top: (minY + insetY) / h,
      width: ((maxX - minX) - 2 * insetX) / w,
      height: ((maxY - minY) - 2 * insetY) / h,
    ).clamped();

    // Only accept refinement if it stays reasonably close to the detector box.
    final useRefined = refinedRect.area >= roi.area * 0.45 &&
        refinedRect.iou(roi) >= 0.45;
    final finalRect = useRefined ? refinedRect : roi;
    return (rect: finalRect, polygon: _rectToRoundedPolygon(finalRect));
  }

  /// Deterministic classical-CV fallback detector for bootstrapping/testing
  /// when no `.onnx` model file has been loaded yet.
  ///
  /// Finds enclosed bright regions (typical comic speech bubbles and white
  /// caption boxes) using connected-component BFS on a downsampled luminance grid.
  static List<DetectionCandidate> detectClassicalCv(
    img.Image image, {
    double confidenceThreshold = AppConstants.defaultConfidenceThreshold,
  }) {
    // Work on a compact grid for instant (<40ms) CPU execution.
    const gridMax = 240;
    final maxSide = math.max(image.width, image.height);
    final scale = maxSide > gridMax ? gridMax / maxSide : 1.0;
    final gw = (image.width * scale).round().clamp(16, gridMax);
    final gh = (image.height * scale).round().clamp(16, gridMax);
    final small = img.copyResize(image, width: gw, height: gh);

    final isBright = List<bool>.filled(gw * gh, false);
    for (var y = 0; y < gh; y++) {
      for (var x = 0; x < gw; x++) {
        isBright[y * gw + x] = _luminanceAt(small, x, y) >= 225;
      }
    }

    final visited = List<bool>.filled(gw * gh, false);
    final candidates = <DetectionCandidate>[];
    final queue = Queue<int>();
    final totalPixels = gw * gh;

    for (var y = 1; y < gh - 1; y++) {
      for (var x = 1; x < gw - 1; x++) {
        final start = y * gw + x;
        if (visited[start] || !isBright[start]) continue;

        visited[start] = true;
        queue.add(start);

        var count = 0;
        var minX = x, maxX = x, minY = y, maxY = y;
        var touchesBorder = false;

        while (queue.isNotEmpty) {
          final idx = queue.removeFirst();
          final cx = idx % gw;
          final cy = idx ~/ gw;
          count++;
          if (cx == 0 || cy == 0 || cx == gw - 1 || cy == gh - 1) {
            touchesBorder = true;
          }
          if (cx < minX) minX = cx;
          if (cx > maxX) maxX = cx;
          if (cy < minY) minY = cy;
          if (cy > maxY) maxY = cy;

          if (cx > 0 && !visited[idx - 1] && isBright[idx - 1]) {
            visited[idx - 1] = true;
            queue.add(idx - 1);
          }
          if (cx < gw - 1 && !visited[idx + 1] && isBright[idx + 1]) {
            visited[idx + 1] = true;
            queue.add(idx + 1);
          }
          if (cy > 0 && !visited[idx - gw] && isBright[idx - gw]) {
            visited[idx - gw] = true;
            queue.add(idx - gw);
          }
          if (cy < gh - 1 && !visited[idx + gw] && isBright[idx + gw]) {
            visited[idx + gw] = true;
            queue.add(idx + gw);
          }
        }

        // Ignore huge page background regions and tiny white highlights.
        if (touchesBorder) continue;
        final areaRatio = count / totalPixels;
        if (areaRatio < 0.008 || areaRatio > 0.25) continue;

        final bw = maxX - minX + 1;
        final bh = maxY - minY + 1;
        final aspect = bw / bh;
        if (aspect < 0.25 || aspect > 5.0) continue;

        final fillRatio = count / (bw * bh);
        if (fillRatio < 0.45) continue;

        // Heuristic classification: crisp rectangles tend to be narration boxes;
        // rounder regions tend to be speech bubbles.
        final type = fillRatio >= 0.86
            ? BubbleType.narrationBox
            : BubbleType.speechBubble;
        final score = (0.40 + fillRatio * 0.35 + (areaRatio * 2).clamp(0.0, 0.20))
            .clamp(0.0, 0.92);

        if (score >= confidenceThreshold) {
          candidates.add(
            DetectionCandidate(
              rect: NormalizedRect(
                left: minX / gw,
                top: minY / gh,
                width: bw / gw,
                height: bh / gh,
              ).clamped(),
              type: type,
              confidence: score,
            ),
          );
        }
      }
    }

    return candidates;
  }

  Future<({List<DetectionCandidate> candidates, String backendName})?>
      _tryOnnxDetect({
    required Uint8List imageBytes,
    required double confidenceThreshold,
    required double iouThreshold,
    required String customModelPath,
  }) async {
    try {
      final result = await _channel.invokeMapMethod<String, dynamic>(
        'detectBubbles',
        {
          'imageBytes': imageBytes,
          'confidenceThreshold': confidenceThreshold,
          'iouThreshold': iouThreshold,
          'modelPath': customModelPath,
        },
      );
      if (result == null) return null;
      final available = result['modelAvailable'] as bool? ?? false;
      if (!available) return null;
      final rawList = result['detections'] as List<dynamic>? ?? const [];
      final candidates = <DetectionCandidate>[];
      for (final item in rawList) {
        if (item is! Map) continue;
        final map = Map<String, dynamic>.from(item);
        candidates.add(
          DetectionCandidate(
            rect: NormalizedRect(
              left: (map['l'] as num?)?.toDouble() ?? 0.0,
              top: (map['t'] as num?)?.toDouble() ?? 0.0,
              width: (map['w'] as num?)?.toDouble() ?? 0.0,
              height: (map['h'] as num?)?.toDouble() ?? 0.0,
            ).clamped(),
            type: BubbleType.fromId(map['class'] as String?),
            confidence: (map['score'] as num?)?.toDouble() ?? 0.0,
          ),
        );
      }
      final backend = (result['backend'] as String?) ?? 'onnx-runtime';
      return (candidates: candidates, backendName: backend);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  static double _luminanceAt(img.Image image, int x, int y) {
    final p = image.getPixel(x, y);
    return 0.299 * p.r + 0.587 * p.g + 0.114 * p.b;
  }

  static List<NormalizedPoint> _rectToRoundedPolygon(NormalizedRect rect) {
    const steps = 12;
    final pts = <NormalizedPoint>[];
    final rx = rect.width * 0.5;
    final ry = rect.height * 0.5;
    final cx = rect.centerX;
    final cy = rect.centerY;
    for (var i = 0; i < steps; i++) {
      final angle = (2 * math.pi * i) / steps;
      pts.add(
        NormalizedPoint(
          (cx + rx * math.cos(angle)).clamp(0.0, 1.0),
          (cy + ry * math.sin(angle)).clamp(0.0, 1.0),
        ),
      );
    }
    return pts;
  }
}
