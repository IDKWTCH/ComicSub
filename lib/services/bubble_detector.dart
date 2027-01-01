import 'dart:collection';
import 'dart:io';
import 'dart:isolate';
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

/// Vertical slice window used when running bubble detection on tall stitched
/// webtoon/manhwa strips so every panel reaches YOLOv8m at full crisp width.
class VerticalTile {
  const VerticalTile({required this.topPx, required this.heightPx});
  final int topPx;
  final int heightPx;
}

/// High-accuracy on-device comic speech-bubble & narration-box detector.
///
/// Primary engine: Native Android **ONNX Runtime** (`dev.comicsub/detector`)
/// running YOLOv8/YOLOv11 (e.g., `ogkalu/comic-speech-bubble-detector-yolov8m`)
/// with NNAPI/CPU acceleration.
///
/// **Smart Tall-Strip Tiling:** For stitched webtoon/manhwa images
/// (`height / width > 2.2`, such as 10 pages glued vertically into one file),
/// automatically slices the strip into overlapping full-width windows, detects
/// on every window at crisp resolution, maps detections back to global `[0, 1]`
/// coordinates, and merges overlaps with IoU + containment NMS.
class BubbleDetector {
  BubbleDetector({MethodChannel? channel})
      : _channel = channel ?? const MethodChannel(AppConstants.detectorChannel);

  final MethodChannel _channel;

  static const double _tallStripAspectThreshold = 2.2;
  static const double _tileHeightWidthRatio = 1.45;
  static const double _tileOverlapRatio = 0.25;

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

  /// Reports active detector engine name (`onnx-...` or `classical-cv-fallback`).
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

  /// Runs bubble detection on [pageBytes] (with automatic overlapping tiling for
  /// tall stitched manhwa strips), applies IoU + containment NMS, extracts
  /// interior fill colors, and returns bubbles sorted by [readingMode].
  Future<({List<ComicBubble> bubbles, String backendName})> detectBubbles({
    required Uint8List pageBytes,
    required int pageIndex,
    required ReadingMode readingMode,
    double confidenceThreshold = AppConstants.defaultConfidenceThreshold,
    double iouThreshold = AppConstants.defaultIouThreshold,
    String customModelPath = '',
  }) async {
    // Decode & cap ONLY width (never crush tall stitched strip height!).
    final working = await Isolate.run(() {
      final raw = img.decodeImage(pageBytes);
      if (raw == null) return null;
      return downsampleForManhwaOcr(raw, maxWidth: 1152);
    });
    if (working == null) {
      return (bubbles: const <ComicBubble>[], backendName: 'decode-error');
    }

    final tiles = computeVerticalTiles(working.width, working.height);
    final allCandidates = <DetectionCandidate>[];
    var backendName = 'classical-cv-fallback';
    var onnxAvailable = Platform.isAndroid;

    for (final tile in tiles) {
      final tileImg = tiles.length == 1
          ? working
          : img.copyCrop(
              working,
              x: 0,
              y: tile.topPx,
              width: working.width,
              height: tile.heightPx,
            );

      List<DetectionCandidate> tileCandidates = const [];

      if (onnxAvailable) {
        final tileJpg = Uint8List.fromList(img.encodeJpg(tileImg, quality: 92));
        final onnxResult = await _tryOnnxDetect(
          imageBytes: tileJpg,
          confidenceThreshold: confidenceThreshold,
          iouThreshold: iouThreshold,
          customModelPath: customModelPath,
        );
        if (onnxResult != null) {
          tileCandidates = onnxResult.candidates;
          backendName = onnxResult.backendName;
        } else {
          // Model missing/unavailable: skip further channel round-trips.
          onnxAvailable = false;
        }
      }

      if (!onnxAvailable) {
        tileCandidates = detectClassicalCv(
          tileImg,
          confidenceThreshold: confidenceThreshold,
        );
      }

      // Map tile-local normalized coordinates back to full-strip [0.0, 1.0].
      final fullH = working.height.toDouble();
      for (final c in tileCandidates) {
        final globalTop = (tile.topPx + c.rect.top * tile.heightPx) / fullH;
        final globalHeight = (c.rect.height * tile.heightPx) / fullH;
        // Ignore tiny sliver fragments truncated at an interior tile seam;
        // the overlapping neighbor tile captures the full bubble cleanly.
        final touchesTopSeam = tile.topPx > 0 && c.rect.top < 0.015;
        final touchesBottomSeam =
            (tile.topPx + tile.heightPx) < working.height && c.rect.bottom > 0.985;
        if ((touchesTopSeam || touchesBottomSeam) && c.rect.height < 0.06) {
          continue;
        }
        allCandidates.add(
          DetectionCandidate(
            rect: NormalizedRect(
              left: c.rect.left,
              top: globalTop,
              width: c.rect.width,
              height: globalHeight,
            ).clamped(),
            type: c.type,
            confidence: c.confidence,
          ),
        );
      }
    }

    // Global IoU + containment NMS merges overlapping tile detections cleanly.
    final suppressed = applyNms(
      allCandidates,
      iouThreshold: iouThreshold,
      confidenceThreshold: confidenceThreshold,
    );

    final isOnnxBackend = backendName.startsWith('onnx');
    final bubbles = <ComicBubble>[];
    for (var i = 0; i < suppressed.length; i++) {
      final c = suppressed[i];
      // Preserve accurate YOLOv8m boxes instead of aggressively shrinking them;
      // only run aggressive contour tightening on the classical-CV fallback.
      final rect = isOnnxBackend
          ? c.rect
          : refineBubbleContour(working, c.rect).rect;
      final polygon = _rectToRoundedPolygon(rect);
      final cleanStyle = BubbleCleaner.analyzeBubbleFill(working, rect);
      final shape = BubbleCleaner.detectBubbleShape(
        working,
        rect,
        cleanStyle.fillColorArgb,
        type: c.type,
      );
      bubbles.add(
        ComicBubble(
          id: 'p${pageIndex}_b$i',
          pageIndex: pageIndex,
          rect: rect,
          type: c.type,
          confidence: c.confidence,
          polygonMask: polygon,
          backgroundColorArgb: cleanStyle.fillColorArgb,
          textColorArgb: cleanStyle.textColorArgb,
          featherRatio: cleanStyle.featherRatio,
          shape: shape,
        ),
      );
    }

    final sorted = ReadingOrderSorter.sortBubbles(bubbles, readingMode);
    return (
      bubbles: sorted,
      backendName: tiles.length > 1
          ? '$backendName · ${tiles.length} tiles'
          : backendName,
    );
  }

  /// Computes overlapping vertical windows for tall stitched manhwa/webtoon
  /// strips. Normal comic pages return a single full-page tile.
  static List<VerticalTile> computeVerticalTiles(int width, int height) {
    if (width <= 0 || height <= 0) {
      return const [VerticalTile(topPx: 0, heightPx: 1)];
    }
    final aspect = height / width;
    if (aspect <= _tallStripAspectThreshold) {
      return [VerticalTile(topPx: 0, heightPx: height)];
    }

    final tileH = (width * _tileHeightWidthRatio).round().clamp(320, height);
    final stride = (tileH * (1.0 - _tileOverlapRatio)).round().clamp(160, tileH);

    final tiles = <VerticalTile>[];
    var top = 0;
    while (top + tileH < height) {
      tiles.add(VerticalTile(topPx: top, heightPx: tileH));
      top += stride;
    }
    // Always include a bottom-aligned final tile covering the strip end.
    final lastTop = math.max(0, height - tileH);
    if (tiles.isEmpty || tiles.last.topPx != lastTop) {
      tiles.add(VerticalTile(topPx: lastTop, heightPx: math.min(tileH, height)));
    }
    return tiles;
  }

  /// Caps width while preserving full vertical aspect ratio so stitched
  /// webtoon/manhwa strips NEVER get crushed into blurry slivers.
  static img.Image downsampleForManhwaOcr(
    img.Image source, {
    int maxWidth = 1200,
    int maxSinglePageHeight = 2000,
  }) {
    final isTallStrip = source.height / math.max(1, source.width) > _tallStripAspectThreshold;
    if (isTallStrip) {
      if (source.width <= maxWidth) return source;
      final scale = maxWidth / source.width;
      return img.copyResize(
        source,
        width: maxWidth,
        height: (source.height * scale).round().clamp(1, 32000),
        interpolation: img.Interpolation.linear,
      );
    }

    // Standard single comic page: fit inside (maxWidth, maxSinglePageHeight).
    final scaleW = source.width > maxWidth ? maxWidth / source.width : 1.0;
    final scaleH = source.height > maxSinglePageHeight
        ? maxSinglePageHeight / source.height
        : 1.0;
    final scale = math.min(scaleW, scaleH);
    if (scale >= 1.0) return source;
    return img.copyResize(
      source,
      width: (source.width * scale).round().clamp(1, maxWidth),
      height: (source.height * scale).round().clamp(1, maxSinglePageHeight),
      interpolation: img.Interpolation.linear,
    );
  }

  /// Legacy helper kept for compatibility with non-tiled callers.
  static img.Image downsampleForInference(
    img.Image source, {
    int maxDimension = AppConstants.maxInferenceDimension,
  }) {
    return downsampleForManhwaOcr(
      source,
      maxWidth: maxDimension,
      maxSinglePageHeight: maxDimension,
    );
  }

  /// Greedy NMS with **IoU + containment suppression** so both overlapping
  /// tile duplicates AND nested inner/outer boxes are cleanly deduplicated.
  static List<DetectionCandidate> applyNms(
    List<DetectionCandidate> candidates, {
    double iouThreshold = AppConstants.defaultIouThreshold,
    double confidenceThreshold = AppConstants.defaultConfidenceThreshold,
    double containmentThreshold = 0.80,
  }) {
    final filtered = candidates
        .where((c) => c.confidence >= confidenceThreshold)
        .toList()
      ..sort((a, b) => b.confidence.compareTo(a.confidence));

    final kept = <DetectionCandidate>[];
    for (final candidate in filtered) {
      var suppresses = false;
      for (final existing in kept) {
        if (candidate.rect.iou(existing.rect) >= iouThreshold) {
          suppresses = true;
          break;
        }
        // Check containment overlap (prevents giant box + duplicate inner box).
        final contain = _containmentRatio(candidate.rect, existing.rect);
        if (contain >= containmentThreshold) {
          suppresses = true;
          break;
        }
      }
      if (!suppresses) {
        kept.add(candidate);
      }
    }
    return kept;
  }

  static double _containmentRatio(NormalizedRect a, NormalizedRect b) {
    final interLeft = math.max(a.left, b.left);
    final interTop = math.max(a.top, b.top);
    final interRight = math.min(a.right, b.right);
    final interBottom = math.min(a.bottom, b.bottom);
    final interW = (interRight - interLeft).clamp(0.0, 1.0);
    final interH = (interBottom - interTop).clamp(0.0, 1.0);
    final interArea = interW * interH;
    final minArea = math.min(a.area, b.area);
    if (minArea <= 0.0) return 0.0;
    return interArea / minArea;
  }

  /// Secondary contour refinement used mainly for classical-CV fallback ROIs.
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

    final insetX = (maxX - minX) * 0.02;
    final insetY = (maxY - minY) * 0.02;
    final refinedRect = NormalizedRect(
      left: (minX + insetX) / w,
      top: (minY + insetY) / h,
      width: ((maxX - minX) - 2 * insetX) / w,
      height: ((maxY - minY) - 2 * insetY) / h,
    ).clamped();

    final useRefined = refinedRect.area >= roi.area * 0.55 &&
        refinedRect.iou(roi) >= 0.55;
    final finalRect = useRefined ? refinedRect : roi;
    return (rect: finalRect, polygon: _rectToRoundedPolygon(finalRect));
  }

  /// Deterministic classical-CV fallback detector for bootstrapping/testing
  /// when no `.onnx` model file has been loaded yet.
  static List<DetectionCandidate> detectClassicalCv(
    img.Image image, {
    double confidenceThreshold = AppConstants.defaultConfidenceThreshold,
  }) {
    const gridMax = 280;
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

        if (touchesBorder) continue;
        final areaRatio = count / totalPixels;
        if (areaRatio < 0.008 || areaRatio > 0.25) continue;

        final bw = maxX - minX + 1;
        final bh = maxY - minY + 1;
        final aspect = bw / bh;
        if (aspect < 0.25 || aspect > 5.0) continue;

        final fillRatio = count / (bw * bh);
        if (fillRatio < 0.45) continue;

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
